/// Where Next / Previous land in a play queue. Pure functions so the rules
/// are unit-testable without an audio player.
library;

/// The index after [current] in a queue of [length], or null at the end.
/// [wrap] loops back to the first item (repeat-all, or a list of live
/// stations, which behaves like a radio dial).
int? nextIndex(int current, int length, {required bool wrap}) {
  if (length <= 0) return null;
  if (current + 1 < length) return current + 1;
  return wrap ? 0 : null;
}

/// The index before [current], or null at the start. [wrap] jumps from the
/// first item to the last.
int? previousIndex(int current, int length, {required bool wrap}) {
  if (length <= 0) return null;
  if (current > 0 && current <= length) return current - 1;
  return wrap ? length - 1 : null;
}
