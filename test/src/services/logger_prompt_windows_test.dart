import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:fvm/src/models/config_model.dart';
import 'package:fvm/src/services/logger_service.dart';
import 'package:fvm/src/utils/context.dart';
import 'package:fvm/src/utils/terminal_prompt.dart';
import 'package:test/test.dart';
import 'package:win32/win32.dart';

import '../../testing_helpers/fake_prompt_terminal.dart';

Future<void> main([List<String> args = const []]) async {
  if (args.contains('--private-console')) {
    using(_checkPrompts);
    return;
  }

  test('Windows prompts read console events and restore the input mode',
      () async {
    final child = await Process.start(Platform.resolvedExecutable, [
      'test/src/services/logger_prompt_windows_test.dart',
      '--private-console',
    ]);
    unawaited(child.stdout.drain<void>());
    final errors = child.stderr.transform(systemEncoding.decoder).join();
    try {
      final status = await child.exitCode.timeout(const Duration(seconds: 30));
      expect(status, 0, reason: await errors);
    } on TimeoutException {
      child.kill();
      fail('Windows prompt blocked waiting for another key.');
    }
  }, skip: !Platform.isWindows, timeout: const Timeout(Duration(minutes: 1)));
}

// The harness runs with piped output. Keep the production console key reader.
class _InputConsole extends ConsoleTerminal {
  @override
  int get columns => 80;

  @override
  void write(String text) {}
}

// win32 5.x exposes ReadConsoleInput but omits the corresponding writer.
final _writeInput = DynamicLibrary.open('kernel32.dll').lookupFunction<
    Int32 Function(IntPtr, Pointer<INPUT_RECORD>, Uint32, Pointer<Uint32>),
    int Function(int, Pointer<INPUT_RECORD>, int, Pointer<Uint32>)>(
  'WriteConsoleInputW',
);

void _checkPrompts(Arena arena) {
  void check(int success, String operation) {
    if (success == 0) {
      throw StateError('$operation failed (Win32 ${GetLastError()})');
    }
  }

  // Never inject keystrokes into a developer's terminal or a test runner.
  FreeConsole();
  check(AllocConsole(), 'AllocConsole');
  arena.onReleaseAll(FreeConsole);
  final input = CreateFile(
    r'CONIN$'.toNativeUtf16(allocator: arena),
    GENERIC_ACCESS_RIGHTS.GENERIC_READ | GENERIC_ACCESS_RIGHTS.GENERIC_WRITE,
    FILE_SHARE_MODE.FILE_SHARE_READ | FILE_SHARE_MODE.FILE_SHARE_WRITE,
    nullptr,
    FILE_CREATION_DISPOSITION.OPEN_EXISTING,
    0,
    0,
  );
  if (input == INVALID_HANDLE_VALUE) throw StateError('Could not open CONIN.');
  arena.using(input, CloseHandle);
  check(SetStdHandle(STD_HANDLE.STD_INPUT_HANDLE, input), 'SetStdHandle');

  final mode = arena<Uint32>();
  check(GetConsoleMode(input, mode), 'GetConsoleMode');
  final savedMode = mode.value;
  final logger = Logger(
    FvmContext.raw(
      debugLabel: 'windows-console',
      workingDirectory: Directory.current.path,
      config: const AppConfig(),
      appConfigPath: '',
      generators: const {},
      environment: const {},
    ),
    terminal: _InputConsole(),
    exitProcess: fakeExit,
  );

  void press(int key, int char, {bool ctrl = false}) {
    final event = arena<INPUT_RECORD>()..ref.EventType = 1; // KEY_EVENT
    event.ref.KeyEvent
      ..bKeyDown = 1
      ..wRepeatCount = 1
      ..wVirtualKeyCode = key
      ..UnicodeChar = char
      ..dwControlKeyState = ctrl ? 0x0008 : 0; // LEFT_CTRL_PRESSED
    final written = arena<Uint32>();
    // Before the reader starts, Ctrl+C would signal the whole process group.
    if (ctrl) {
      check(
          SetConsoleMode(
              input, savedMode & ~CONSOLE_MODE.ENABLE_PROCESSED_INPUT),
          'Disable Ctrl+C handling');
    }
    try {
      check(_writeInput(input, event, 1, written), 'WriteConsoleInputW');
      if (written.value != 1) throw StateError('Missing console key event.');
    } finally {
      if (ctrl) check(SetConsoleMode(input, savedMode), 'Restore input mode');
    }
  }

  void verify(String name, Object Function() ask, Object expected) {
    Object actual;
    try {
      actual = ask();
    } on FakeExit catch (e) {
      actual = e.code;
    }
    check(GetConsoleMode(input, mode), 'GetConsoleMode after $name');
    if (mode.value != savedMode) throw StateError('$name changed input mode.');
    if (actual != expected) {
      throw StateError('$name expected $expected, got $actual');
    }
  }

  bool confirm() => logger.confirm('Remove?', defaultValue: true);
  String select() => logger.select('Pick', options: const ['a', 'b', 'c']);

  // Queue the next key only after the lone Esc has returned.
  press(VIRTUAL_KEY.VK_ESCAPE, 0x1b);
  verify('Esc confirm', confirm, false);
  press(VIRTUAL_KEY.VK_ESCAPE, 0x1b);
  verify('Esc select', select, 64);
  press(VIRTUAL_KEY.VK_C, 3, ctrl: true);
  verify('Ctrl+C', select, 130);
  press(VIRTUAL_KEY.VK_Y, 0x79);
  verify('y', () => logger.confirm('Remove?', defaultValue: false), true);
  press(VIRTUAL_KEY.VK_N, 0x6e);
  verify('n', confirm, false);
  press(VIRTUAL_KEY.VK_DOWN, 0);
  press(VIRTUAL_KEY.VK_RETURN, 0x0d);
  verify('Down', select, 'b');
  press(VIRTUAL_KEY.VK_UP, 0);
  press(VIRTUAL_KEY.VK_RETURN, 0x0d);
  verify('Up', select, 'c');
}
