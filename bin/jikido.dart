import 'dart:io';

import 'package:jikido/src/cli/cli.dart';

/// `fvm dart run bin/jikido.dart --help`
Future<void> main(List<String> arguments) async {
  exitCode = await runCli(arguments);
  // Leaving single-key mode does not let go of stdin, which would otherwise
  // keep the process waiting for a key.
  exit(exitCode);
}
