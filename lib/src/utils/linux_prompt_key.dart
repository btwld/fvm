import 'dart:ffi';
import 'dart:io';

import 'package:dart_console/dart_console.dart';
import 'package:ffi/ffi.dart';

/// dart_console 1.2 uses the macOS VMIN/VTIME offsets on Linux too. Its
/// second read after Esc can block forever. Keep its raw mode and bound
/// only the wait for escape sequence continuations.
Key readLinuxPromptKey(Console console) {
  console.rawMode = true;
  try {
    final byte = stdin.readByteSync();

    return switch (byte) {
      0x03 => Key.control(ControlCharacter.ctrlC),
      -1 || 0x04 => Key.control(ControlCharacter.ctrlD),
      0x0a || 0x0d => Key.control(ControlCharacter.enter),
      0x1b => Key.control(_readEscape()),
      _ => Key.printable(String.fromCharCode(byte)),
    };
  } finally {
    console.rawMode = false;
  }
}

ControlCharacter _readEscape() {
  return using((arena) {
    final input = arena<_PollFd>()
      ..ref.fd = 0 // STDIN_FILENO
      ..ref.events = 1; // POLLIN

    int nextByte() {
      final ready = _poll(input, 1, 100);
      if (ready < 0) throw const StdinException('Cannot poll terminal input');

      return ready == 0 ? -1 : stdin.readByteSync();
    }

    // Both CSI (Esc [) and application mode (Esc O) use A/B for up/down.
    final prefix = nextByte();
    final isSequence = prefix == 0x5b || prefix == 0x4f;

    return switch (isSequence ? nextByte() : prefix) {
      -1 => ControlCharacter.escape,
      0x03 => ControlCharacter.ctrlC,
      0x04 => ControlCharacter.ctrlD,
      0x41 when isSequence => ControlCharacter.arrowUp,
      0x42 when isSequence => ControlCharacter.arrowDown,
      _ => ControlCharacter.unknown,
    };
  });
}

final class _PollFd extends Struct {
  @Int()
  external int fd;

  @Short()
  external int events;

  @Short()
  external int revents;
}

@Native<Int Function(Pointer<_PollFd>, UnsignedLong, Int)>(symbol: 'poll')
external int _poll(Pointer<_PollFd> fds, int count, int timeoutMs);
