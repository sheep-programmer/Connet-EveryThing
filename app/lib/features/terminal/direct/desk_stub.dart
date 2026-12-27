import 'package:flutter/widgets.dart';

import '../terminal_session.dart';

bool directSession(TerminalSession? session) => false;
bool directFiles(TerminalSession? session) => false;
Future<void> browseDirect(
  BuildContext context,
  TerminalSession session,
) async {}
Future<void> openDesk(BuildContext context) async {}
Future<void> saveScreen(BuildContext context, String text) async {}
void loadTerminalPack() {}

void clearDownloadCache() {}
