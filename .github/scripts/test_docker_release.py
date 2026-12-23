"""Docker release checks with no daemon or registry access."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import call, patch

import docker_release as release
from test_ci_draft import ROOT, _items, _mapping, _prepare


AMD = {'platform': {'os': 'linux', 'architecture': 'amd64'}}
ARM = {'platform': {'os': 'linux', 'architecture': 'arm64'}}
ATTESTATION = {'platform': {'os': 'unknown', 'architecture': 'unknown'},
               'annotations': {'vnd.docker.reference.type': 'attestation-manifest'}}
INDEX = json.dumps({'manifests': [AMD, ARM, ATTESTATION]}).encode()
DIGEST = 'sha256:' + hashlib.sha256(INDEX).hexdigest()
OLD = 'sha256:' + 'a' * 64
REPO = release.REPOSITORY


class WorkflowTests(unittest.TestCase):
    def test_cli_inputs_and_release_paths(self):
        def workflow(name):
            return _mapping(_prepare((ROOT / name).read_text()))

        triggers = _mapping(workflow('test-docker.yml')['on'])
        self.assertIn('workflow_call', triggers)
        for event in ['pull_request', 'push']:
            paths = _items(_mapping(triggers[event])['paths'])
            for entry in ['bin/**', 'lib/**', 'pubspec.yaml', 'pubspec.lock',
                          '.docker/**', '.dockerignore', '.github/scripts/*docker*.py']:
                self.assertIn(entry, paths, event)
        jobs = _mapping(workflow('release.yml')['jobs'])
        self.assertEqual(_mapping(jobs['verify-docker'])['uses'],
                         './.github/workflows/test-docker.yml')
        self.assertEqual(_mapping(jobs['deploy-docker'])['needs'],
                         '[release, verify-docker]')


class ArchiveTests(unittest.TestCase):
    def test_tag_and_version(self):
        self.assertEqual(release.version_from_tag('v4.4.0-beta.2'), '4.4.0-beta.2')
        for tag in ['main', 'v', 'v04.0.1', 'v4.0.1/rc', 'v4.0.1-..', 'v4.0.1+invalid']:
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                release.version_from_tag(tag)
        with patch.dict(os.environ, RELEASE_TAG='v99.0.0'), \
                patch.object(Path, 'read_text', return_value='version: 4.3.3'), \
                self.assertRaisesRegex(ValueError, 'pubspec'):
            release.verify('archive')

    def test_only_two_runnable_platforms(self):
        release.validate_index(INDEX)
        v8 = {'platform': dict(ARM['platform'], variant='v8')}
        release.validate_index(json.dumps({'manifests': [AMD, v8]}))
        for manifests in [[AMD], [ARM, ARM, AMD], [AMD, ARM, {}],
                          [AMD, ARM, {'platform': ATTESTATION['platform']}],
                          [AMD, ARM, {'platform': {'os': 'linux', 'architecture': '386'}}],
                          [AMD, {'platform': dict(ARM['platform'], variant='v7')}]]:
            with self.subTest(manifests=manifests), self.assertRaises(ValueError):
                release.validate_index(json.dumps({'manifests': manifests}))

    @patch('docker_release.subprocess.run')
    @patch('docker_release.subprocess.check_output')
    def test_release_archive_to_offline_smoke_and_handoff(self, output, run):
        with tempfile.TemporaryDirectory() as folder:
            archive = Path(folder) / 'fvm.tar'
            archive.write_bytes(b'test')
            result = Path(folder) / 'output'
            output.side_effect = [INDEX, 'linux/amd64', '   62\n4.3.3\n',
                                  'linux/arm64', ' 183\n4.3.3\n', INDEX, INDEX]
            with patch.dict(os.environ, RELEASE_TAG='v4.3.3', GITHUB_OUTPUT=str(result)), \
                    patch.object(Path, 'read_text', return_value='version: 4.3.3'):
                release.verify(archive)
            self.assertEqual(run.call_count, 2)
            for index in [2, 4]:
                self.assertIn('--network=none', output.call_args_list[index].args[0])
                self.assertIn('--pull=never', output.call_args_list[index].args[0])
            values = dict(line.split('=') for line in result.read_text().splitlines())
            self.assertEqual(values['digest'], DIGEST)
            release.check(archive, values['checksum'], DIGEST)
            with self.assertRaisesRegex(ValueError, 'Wrong index'):
                release.check(archive, values['checksum'], OLD)
            archive.write_bytes(b'changed')
            with self.assertRaisesRegex(ValueError, 'Corrupt'):
                release.check(archive, values['checksum'], DIGEST)

    @patch('docker_release.subprocess.run')
    @patch('docker_release.subprocess.check_output')
    def test_wrong_label_executable_or_version(self, output, run):
        for replies in [['linux/arm64'], ['linux/amd64', '183\n4.3.3'],
                        ['linux/amd64', '62\n4.3.2']]:
            output.side_effect = replies
            with self.subTest(replies=replies), self.assertRaises(ValueError):
                release.smoke_test('fixture', 'amd64', '4.3.3')


@patch('docker_release.record')
@patch('docker_release.subprocess.run')
@patch('docker_release.subprocess.check_output')
class PromotionTests(unittest.TestCase):
    def test_publish_once_and_retry(self, output, run, record):
        output.side_effect = [b'{"Tags":[]}', INDEX, b'{"Tags":["4.3.3"]}', INDEX]
        for _ in range(2):
            release.publish('fvm.tar', 'v4.3.3', DIGEST)
        run.assert_called_once_with(['skopeo', 'copy', '--all', '--preserve-digests',
                                     'oci-archive:fvm.tar', f'{REPO}:4.3.3'], check=True)

    def test_conflict_and_lookup_failure_never_overwrite_a_tag(self, output, run, record):
        output.side_effect = [b'{"Tags":["4.3.3"]}', INDEX,
                              subprocess.CalledProcessError(1, 'skopeo'), INDEX]
        with self.assertRaises(ValueError):
            release.publish('fvm.tar', 'v4.3.3', OLD)
        with self.assertRaises(subprocess.CalledProcessError):
            release.publish('fvm.tar', 'v4.3.3', OLD)
        with self.assertRaises(ValueError):
            release.promote('v4.3.3', OLD)
        run.assert_not_called()

    def test_latest_by_digest(self, output, run, record):
        output.side_effect = [INDEX, b'{"Tags":[]}', INDEX]
        release.promote('v4.3.3', DIGEST)
        run.assert_called_once_with(['skopeo', 'copy', '--all', '--preserve-digests',
                                     f'{REPO}@{DIGEST}', f'{REPO}:latest'], check=True)

    def test_latest_rollback_after_interrupted_copy_or_bad_readback(self, output, run, record):
        old = b'{"schemaVersion":2}'
        previous = 'sha256:' + hashlib.sha256(old).hexdigest()
        copy = ['skopeo', 'copy', '--all', '--preserve-digests']
        for interrupted in [True, False]:
            run.reset_mock()
            run.side_effect = [subprocess.CalledProcessError(1, 'skopeo'), None] if interrupted else None
            tags = b'{"Tags":["latest"]}'
            readback = [] if interrupted else [b'not a manifest']
            output.side_effect = [INDEX, tags, old, *readback, tags, INDEX, old]
            with self.subTest(interrupted=interrupted), self.assertRaises(
                    subprocess.CalledProcessError if interrupted else ValueError):
                release.promote('v4.3.3', DIGEST)
            self.assertEqual(run.call_args_list, [
                call(copy + [f'{REPO}@{DIGEST}', f'{REPO}:latest'], check=True),
                call(copy + [f'{REPO}@{previous}', f'{REPO}:latest'], check=True),
            ])
            record.assert_called_with(f'Restored `latest` to `{previous}`')

    def test_failed_copy_leaves_unchanged_and_concurrently_updated_tags_alone(self, output, run, record):
        tags = b'{"Tags":["latest"]}'
        for live in [b'old', b'another release']:
            run.reset_mock()
            run.side_effect = subprocess.CalledProcessError(1, 'skopeo')
            output.side_effect = [INDEX, tags, b'old', tags, live]
            with self.subTest(live=live), self.assertRaises(subprocess.CalledProcessError):
                release.promote('v4.3.3', DIGEST)
            self.assertEqual(run.call_count, 1)
