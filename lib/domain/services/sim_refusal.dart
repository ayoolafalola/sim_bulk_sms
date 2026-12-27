/// Error codes that mean the SIM or its network refused a text (no airtime,
/// no signal, blocked by the carrier). Not the ones about the number or the
/// text itself, nor a text that went in part.
bool simRefused(String? code) {
  if (const {'generic_failure', 'no_service', 'radio_off'}.contains(code)) return true;
  final n = int.tryParse((code ?? '').startsWith('error_') ? code!.substring(6) : '');
  // Android's codes for a text or number it can't take: a bad text, short
  // codes, a bad argument, format or encoding.
  return n != null && !const {3, 7, 8, 104, 107, 109}.contains(n);
}
