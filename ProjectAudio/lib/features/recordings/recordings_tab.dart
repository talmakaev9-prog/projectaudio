import 'package:flutter/material.dart';

import '../shell/placeholder_tab.dart';

class RecordingsTab extends StatelessWidget {
  const RecordingsTab({super.key});

  @override
  Widget build(BuildContext context) {
    return const PlaceholderTab(
      icon: Icons.fiber_manual_record,
      title: 'Recordings',
      subtitle: 'Live radio recordings saved to local storage.',
    );
  }
}
