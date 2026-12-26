/// The words people reply to stop (or allow again) texts.
enum ReplyWord { stop, start }

const _stopAnywhereFirst = {'stop', 'stopall', 'unsubscribe', 'optout'};
const _stopAlone = {'cancel', 'end', 'quit', 'revoke'};
const _startAlone = {'start', 'unstop'};

/// "STOP", "Stop texting me" and "unsubscribe" stop; "cancel", "end" and
/// "quit" only on their own ("End of the month is fine" is an answer).
ReplyWord? replyWord(String body) {
  final words = body.toLowerCase().split(RegExp(r'[^a-z]+')).where((w) => w.isNotEmpty).toList();
  if (words.isEmpty) return null;
  if (_stopAnywhereFirst.contains(words.first)) return ReplyWord.stop;
  if (words.length > 1) return null;
  if (_stopAlone.contains(words.first)) return ReplyWord.stop;
  return _startAlone.contains(words.first) ? ReplyWord.start : null;
}
