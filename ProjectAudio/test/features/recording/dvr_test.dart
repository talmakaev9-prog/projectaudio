import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/features/recording/application/dvr.dart';

DvrEntry e({
  bool timefree = false,
  DvrStatus status = DvrStatus.scheduled,
  int start = 1000000,
  int end = 2000000,
}) => DvrEntry(
  id: 'x',
  stationName: 'S',
  title: 'T',
  startsAt: start,
  endsAt: end,
  timefree: timefree,
  status: status,
  ft: '20260101000000',
  to: '20260101010000',
  radikoStationId: 'TBS',
);

DateTime at(int ms) => DateTime.fromMillisecondsSinceEpoch(ms);

void main() {
  test('timefree: saved a few minutes after the end, expires after 7 days', () {
    final x = e(timefree: true);
    expect(dvrActionFor(x, at(1500000), recorderBusy: false), DvrAction.none);
    expect(
      dvrActionFor(x, at(2000000 + 60000), recorderBusy: false),
      DvrAction.none,
    );
    expect(
      dvrActionFor(x, at(2000000 + 4 * 60000), recorderBusy: false),
      DvrAction.saveTimefree,
    );
    expect(
      dvrActionFor(x, at(2000000 + 8 * 24 * 3600000), recorderBusy: false),
      DvrAction.expired,
    );
  });

  test(
    'live timers start at the start time, stop at the end, or are missed',
    () {
      expect(
        dvrActionFor(e(), at(999999), recorderBusy: false),
        DvrAction.none,
      );
      expect(
        dvrActionFor(e(), at(1000000), recorderBusy: false),
        DvrAction.startLive,
      );
      expect(
        dvrActionFor(e(), at(1000000), recorderBusy: true),
        DvrAction.none,
      );
      expect(
        dvrActionFor(
          e(status: DvrStatus.recording),
          at(2000000),
          recorderBusy: true,
        ),
        DvrAction.stopLive,
      );
      expect(
        dvrActionFor(e(), at(2000001), recorderBusy: false),
        DvrAction.missed,
      );
      expect(
        dvrActionFor(e(status: DvrStatus.done), at(5), recorderBusy: false),
        DvrAction.none,
      );
    },
  );

  test('JSON round trip; in-progress work restarts as scheduled', () {
    final saving = e(timefree: true, status: DvrStatus.saving);
    final back = DvrEntry.fromJson(saving.toJson())!;
    expect(back.status, DvrStatus.scheduled);
    expect(back.timefree, isTrue);
    expect(back.ft, '20260101000000');
    expect(decodeDvr('not json'), isEmpty);
  });
}
