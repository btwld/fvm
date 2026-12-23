"""Check a Buildx OCI archive and promote its exact index without rebuilding."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys


REPOSITORY = 'docker://docker.io/leoafarias/fvm'
# ELF e_machine for AMD64 and AArch64. QEMU can mask a mislabeled binary.
MACHINES = {'amd64': '62', 'arm64': '183'}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def version_from_tag(tag):
    number = r'(?:0|[1-9][0-9]*)'
    identifier = rf'(?:{number}|[0-9]*[A-Za-z-][A-Za-z0-9-]*)'
    require(re.fullmatch(rf'v{number}\.{number}\.{number}(-{identifier}(\.{identifier})*)?', tag),
            'Expected a v-prefixed release tag compatible with Docker')
    return tag[1:]


def validate_index(raw):
    manifests = json.loads(raw).get('manifests', [])
    platforms = set()
    for descriptor in manifests:
        platform = descriptor.get('platform', {})
        arch = platform.get('architecture')
        kind = descriptor.get('annotations', {}).get('vnd.docker.reference.type')
        if kind == 'attestation-manifest' and arch == platform.get('os') == 'unknown':
            continue
        require(platform.get('os') == 'linux' and arch in MACHINES and arch not in platforms,
                f'Unexpected or duplicate platform: {platform}')
        require(not platform.get('variant') or (arch == 'arm64' and platform['variant'] == 'v8'),
                f'Unsupported variant: {platform}')
        platforms.add(arch)
    require(platforms == MACHINES.keys(), 'Expected both Linux AMD64 and ARM64')


def digest(ref, *, validate=True):
    raw = subprocess.check_output(['skopeo', 'inspect', '--raw', ref])
    if validate:
        validate_index(raw)
    return 'sha256:' + hashlib.sha256(raw).hexdigest()


def checksum(archive):
    sha = hashlib.sha256()
    with open(archive, 'rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            sha.update(chunk)
    return sha.hexdigest()


def smoke_test(source, arch, expected):
    image = f'fvm:test-{arch}'
    subprocess.run(['skopeo', '--override-os', 'linux', '--override-arch', arch,
                    'copy', source, f'docker-daemon:{image}'], check=True)
    platform = subprocess.check_output(
        ['docker', 'image', 'inspect', '--format', '{{.Os}}/{{.Architecture}}', image],
        text=True).strip()
    require(platform == f'linux/{arch}', f'Wrong image platform: {platform}')
    lines = subprocess.check_output(
        ['docker', 'run', '--rm', '--pull=never', '--network=none', '--platform', platform,
         image, 'sh', '-ec', 'od -An -tu2 -j18 -N2 "$(command -v fvm)"\nfvm --version'],
        text=True).splitlines()
    require([line.strip() for line in lines] == [MACHINES[arch], expected],
            f'Expected {arch} FVM {expected}, got {lines}')


def verify(archive):
    expected = next(line.split()[1] for line in Path('pubspec.yaml').read_text().splitlines()
                    if line.startswith('version:'))
    if os.environ.get('RELEASE_TAG'):
        require(version_from_tag(os.environ['RELEASE_TAG']) == expected,
                'Release tag does not match pubspec.yaml')
    source = f'oci-archive:{archive}'
    index = digest(source)
    for arch in MACHINES:
        smoke_test(source, arch, expected)
    output = f'digest={index}\nchecksum={checksum(archive)}'
    print(output)
    if 'GITHUB_OUTPUT' in os.environ:
        with open(os.environ['GITHUB_OUTPUT'], 'a') as stream:
            print(output, file=stream)


def check(archive, expected_checksum, expected_digest):
    require(checksum(archive) == expected_checksum, 'Corrupt archive')
    require(digest(f'oci-archive:{archive}') == expected_digest, 'Wrong index')


def copy_index(source, tag, expected):
    destination = f'{REPOSITORY}:{tag}'
    subprocess.run(['skopeo', 'copy', '--all', '--preserve-digests',
                    source, destination], check=True)
    # Compare the exact bytes, including for legacy single-platform rollbacks.
    require(digest(destination, validate=False) == expected, f'{tag} digest changed')


def current_digest(tag):
    # A failed lookup (e.g. authentication or network error) is not an absent tag.
    tags = json.loads(subprocess.check_output(['skopeo', 'list-tags', REPOSITORY]))['Tags']
    if tag in tags:
        return digest(f'{REPOSITORY}:{tag}', validate=False)
    return None


def record(message):
    print(message, flush=True)
    if 'GITHUB_STEP_SUMMARY' in os.environ:
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as stream:
            print(message, file=stream)


def publish(archive, tag, expected):
    version = version_from_tag(tag)
    previous = current_digest(version)
    require(previous in (None, expected), f'Refusing to overwrite {version} at {previous}')
    if previous is None:
        copy_index(f'oci-archive:{archive}', version, expected)
    record(f'Verified Docker release `{tag}` at `{expected}`')


def promote(tag, expected):
    version = version_from_tag(tag)
    require(digest(f'{REPOSITORY}:{version}') == expected, 'Release digest mismatch')
    previous = current_digest('latest')
    if previous == expected:
        return
    record(f'Previous `latest` digest: `{previous}`')
    try:
        copy_index(f'{REPOSITORY}@{expected}', 'latest', expected)
    except (subprocess.CalledProcessError, ValueError):
        # A copy can fail after its write. Restore only if our digest is live.
        # Leave an unchanged tag or another publisher's digest alone.
        if previous and current_digest('latest') == expected:
            copy_index(f'{REPOSITORY}@{previous}', 'latest', previous)
            record(f'Restored `latest` to `{previous}`')
        raise
    record(f'Promoted `{tag}` to `latest` at `{expected}`')


if __name__ == '__main__':
    command = sys.argv[1]
    if command == 'verify':
        verify(sys.argv[2])
    elif command == 'check':
        check(sys.argv[2], os.environ['ARCHIVE_SHA256'], os.environ['INDEX_DIGEST'])
    elif command == 'publish':
        publish(sys.argv[2], os.environ['RELEASE_TAG'], os.environ['INDEX_DIGEST'])
    elif command == 'latest':
        promote(os.environ['RELEASE_TAG'], os.environ['INDEX_DIGEST'])
    else:
        sys.exit('Expected verify, check, publish or latest')
