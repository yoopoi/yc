import 'package:flutter/widgets.dart';

class TerminalPage extends StatelessWidget {
  const TerminalPage({
    super.key,
    required String deviceName,
    required String deviceId,
    required bool allowed,
    required Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)
    call,
  });
  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
