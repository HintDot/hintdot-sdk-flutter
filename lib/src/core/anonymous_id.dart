/// The week an anonymous id belongs to: the UTC calendar week from Monday, the period by which the
/// server renews its anonymisation salt by default. An id that changed at another moment would split one
/// user in two inside a period. Returns that Monday as `yyyy-MM-dd`, whose text order is time order.
String anonymousWeekOf(DateTime time) {
  final utc = time.toUtc();
  final monday = DateTime.utc(utc.year, utc.month, utc.day - (utc.weekday - DateTime.monday));
  String two(int value) => value.toString().padLeft(2, '0');
  return '${monday.year.toString().padLeft(4, '0')}-${two(monday.month)}-${two(monday.day)}';
}
