/// Formats a countdown as `mm:ss`, or `h:mm:ss` for the long sittings.
String formatRemaining(Duration remaining) {
  final seconds = remaining.inSeconds;
  final minutes = seconds ~/ 60;
  final secondsPart = (seconds % 60).toString().padLeft(2, '0');
  if (minutes < 60) {
    return '$minutes:$secondsPart';
  }
  final minutesPart = (minutes % 60).toString().padLeft(2, '0');
  return '${minutes ~/ 60}:$minutesPart:$secondsPart';
}
