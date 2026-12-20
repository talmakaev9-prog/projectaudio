import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/data/audio/queue_navigation.dart';

void main() {
  group('nextIndex', () {
    test('moves forward inside the queue', () {
      expect(nextIndex(0, 3, wrap: false), 1);
      expect(nextIndex(1, 3, wrap: true), 2);
    });

    test('stops at the end without wrap', () {
      expect(nextIndex(2, 3, wrap: false), isNull);
    });

    test('wraps to the first item (station dial / repeat all)', () {
      expect(nextIndex(2, 3, wrap: true), 0);
    });

    test('empty queue goes nowhere', () {
      expect(nextIndex(-1, 0, wrap: true), isNull);
    });

    test('nothing loaded yet starts at the first item', () {
      expect(nextIndex(-1, 4, wrap: false), 0);
    });
  });

  group('previousIndex', () {
    test('moves back inside the queue', () {
      expect(previousIndex(2, 3, wrap: false), 1);
    });

    test('stops at the start without wrap', () {
      expect(previousIndex(0, 3, wrap: false), isNull);
    });

    test('wraps from the first to the last item', () {
      expect(previousIndex(0, 3, wrap: true), 2);
    });

    test('empty queue goes nowhere', () {
      expect(previousIndex(0, 0, wrap: true), isNull);
    });
  });
}
