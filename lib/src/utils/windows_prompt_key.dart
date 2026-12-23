import 'dart:ffi';
import 'dart:io';

import 'package:dart_console/dart_console.dart';
import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

/// Console events distinguish Esc from arrow keys without a second byte read.
Key readWindowsPromptKey() {
  return using((arena) {
    final handle = GetStdHandle(STD_HANDLE.STD_INPUT_HANDLE);
    final mode = arena<Uint32>();
    final input = arena<INPUT_RECORD>();
    final count = arena<Uint32>();
    if (GetConsoleMode(handle, mode) == 0) {
      throw const StdinException('Could not read the console input mode.');
    }

    void setMode(int value) {
      if (SetConsoleMode(handle, value) == 0) {
        throw const StdinException('Could not set the console input mode.');
      }
    }

    // Deliver Ctrl+C as a key event and leave unrelated console flags intact.
    const mask = CONSOLE_MODE.ENABLE_PROCESSED_INPUT |
        CONSOLE_MODE.ENABLE_LINE_INPUT |
        CONSOLE_MODE.ENABLE_ECHO_INPUT |
        CONSOLE_MODE.ENABLE_VIRTUAL_TERMINAL_INPUT;
    setMode(mode.value & ~mask);
    try {
      while (true) {
        if (ReadConsoleInput(handle, input, 1, count) == 0 ||
            count.value != 1) {
          throw const StdinException('Could not read console input.');
        }
        const keyEvent = 1;
        if (input.ref.EventType != keyEvent) continue;
        final event = input.ref.KeyEvent;
        if (event.bKeyDown == 0) continue;
        final key = _decodeKey(event);
        if (key != null) return key;
      }
    } finally {
      setMode(mode.value);
    }
  });
}

Key? _decodeKey(KEY_EVENT_RECORD event) {
  const altPressed = 0x0001 | 0x0002; // Right or left Alt.
  const ctrlPressed = 0x0004 | 0x0008; // Right or left Ctrl.
  if (event.dwControlKeyState & altPressed != 0) return null;
  final ctrl = event.dwControlKeyState & ctrlPressed != 0;

  return switch (event.wVirtualKeyCode) {
    VIRTUAL_KEY.VK_ESCAPE => Key.control(ControlCharacter.escape),
    VIRTUAL_KEY.VK_UP => Key.control(ControlCharacter.arrowUp),
    VIRTUAL_KEY.VK_DOWN => Key.control(ControlCharacter.arrowDown),
    VIRTUAL_KEY.VK_RETURN => Key.control(ControlCharacter.enter),
    VIRTUAL_KEY.VK_C when ctrl => Key.control(ControlCharacter.ctrlC),
    VIRTUAL_KEY.VK_D when ctrl => Key.control(ControlCharacter.ctrlD),
    _ => switch (event.UnicodeChar) {
        0 => null,
        0x03 => Key.control(ControlCharacter.ctrlC),
        0x04 => Key.control(ControlCharacter.ctrlD),
        0x0a || 0x0d => Key.control(ControlCharacter.enter),
        0x1b => Key.control(ControlCharacter.escape),
        _ when ctrl => null,
        final code => Key.printable(String.fromCharCode(code)),
      },
  };
}
