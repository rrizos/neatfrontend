part of 'events_page.dart';

// The pieces the events page is drawn from: the featured carousel, the day
// agenda, and the small parts they share (thumbnail, date badge, category
// tag). Kept apart from events_page.dart, which holds the data and the sheets.
//
// Icons are deliberately ones the app already used before this file existed:
// a Shorebird patch cannot add glyphs to the tree-shaken icon font, so a new
// one would render as an empty box on installs that receive this as a patch.

// ── Time ─────────────────────────────────────────────────────────────────────

/// The event's start as a wall-clock time.
///
/// The server stores the time the organiser typed and sends it labelled UTC
/// (see the backend's events.ingest.normalise.as_wall_clock), so its fields
/// are read as they are — converting to the device zone would move a 21:00
/// concert by two or three hours.
DateTime? _eventStart(EventItem e) {
  if (e.date.isEmpty) return null;
  final d = DateTime.tryParse(e.date);
  if (d == null) return null;
  return DateTime(d.year, d.month, d.day, d.hour, d.minute);
}

DateTime _dayOf(DateTime d) => DateTime(d.year, d.month, d.day);

bool _hasClockTime(DateTime d) => d.hour != 0 || d.minute != 0;

String _clock(DateTime d) =>
    '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

bool _isEnglish(BuildContext context) =>
    Localizations.localeOf(context).languageCode == 'en';

const _kElMonthsLong = [
  'Ιανουαρίου', 'Φεβρουαρίου', 'Μαρτίου', 'Απριλίου', 'Μαΐου', 'Ιουνίου',
  'Ιουλίου', 'Αυγούστου', 'Σεπτεμβρίου', 'Οκτωβρίου', 'Νοεμβρίου', 'Δεκεμβρίου',
];
const _kElMonthsBadge = [
  'ΙΑΝ', 'ΦΕΒ', 'ΜΑΡ', 'ΑΠΡ', 'ΜΑΪ', 'ΙΟΥΝ', 'ΙΟΥΛ', 'ΑΥΓ', 'ΣΕΠ', 'ΟΚΤ', 'ΝΟΕ', 'ΔΕΚ',
];
const _kElWeekdaysLong = [
  'Δευτέρα', 'Τρίτη', 'Τετάρτη', 'Πέμπτη', 'Παρασκευή', 'Σάββατο', 'Κυριακή',
];
const _kElWeekdaysShort = ['Δευ', 'Τρί', 'Τετ', 'Πέμ', 'Παρ', 'Σάβ', 'Κυρ'];
const _kEnMonthsLong = [
  'January', 'February', 'March', 'April', 'May', 'June', 'July', 'August',
  'September', 'October', 'November', 'December',
];
const _kEnWeekdaysLong = [
  'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday',
];
const _kEnWeekdaysShort = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

String _monthBadge(BuildContext context, DateTime d) => _isEnglish(context)
    ? _kEnMonthsLong[d.month - 1].substring(0, 3).toUpperCase()
    : _kElMonthsBadge[d.month - 1];

/// "Σήμερα", "Αύριο", or "Σάββατο 25 Οκτωβρίου".
String _dayHeading(BuildContext context, DateTime day, DateTime today) {
  final l10n = AppLocalizations.of(context);
  if (day == today) return l10n.eventsWhenToday;
  if (day == today.add(const Duration(days: 1))) return l10n.eventsWhenTomorrow;
  return _isEnglish(context)
      ? '${_kEnWeekdaysLong[day.weekday - 1]} ${day.day} ${_kEnMonthsLong[day.month - 1]}'
      : '${_kElWeekdaysLong[day.weekday - 1]} ${day.day} ${_kElMonthsLong[day.month - 1]}';
}

/// "Σάβ 25 Οκτ · 21:00" — the compact form used on cards.
String _shortWhen(BuildContext context, DateTime d) {
  final en = _isEnglish(context);
  final weekday = (en ? _kEnWeekdaysShort : _kElWeekdaysShort)[d.weekday - 1];
  final month = en
      ? _kEnMonthsLong[d.month - 1].substring(0, 3)
      : _kElMonthsBadge[d.month - 1][0] +
          _kElMonthsBadge[d.month - 1].substring(1).toLowerCase();
  final date = '$weekday ${d.day} $month';
  return _hasClockTime(d) ? '$date · ${_clock(d)}' : date;
}

/// Upper case the Greek way: capitals carry no accents ("ΤΕΧΝΗ", not "ΤΈΧΝΗ").
String _caps(String text) {
  const plain = {
    'Ά': 'Α', 'Έ': 'Ε', 'Ή': 'Η', 'Ί': 'Ι', 'Ό': 'Ο', 'Ύ': 'Υ', 'Ώ': 'Ω',
    'ΐ': 'Ϊ', 'ΰ': 'Ϋ',
  };
  final upper = text.toUpperCase();
  final out = StringBuffer();
  for (final ch in upper.split('')) {
    out.write(plain[ch] ?? ch);
  }
  return out.toString();
}

// ── Categories ───────────────────────────────────────────────────────────────

class _CategoryStyle {
  const _CategoryStyle.emoji(this.emoji, this.color) : icon = null;
  const _CategoryStyle.icon(this.icon, this.color) : emoji = null;
  final String? emoji;
  // Only the true fallback (no category, not even community) uses an icon
  // rather than an emoji — see _EventThumb. A calendar glyph reads as "no
  // picture yet" the way a pin or a sparkle doesn't, and unlike an emoji it
  // doesn't invite the reader to wonder what the symbol was meant to mean.
  final IconData? icon;
  final Color color;
}

_CategoryStyle _styleFor(EventItem e) =>
    _styleForCategory(e.category, community: e.eventType == 'community');

_CategoryStyle _styleForCategory(String category, {bool community = false}) =>
    switch (category) {
      'Music Concert' => const _CategoryStyle.emoji('🎵', Color(0xff8b5cf6)),
      'Live Concert' => const _CategoryStyle.emoji('🎸', Color(0xffec4899)),
      'Sports' => const _CategoryStyle.emoji('⚽', Color(0xff10b981)),
      'Art & Culture' => const _CategoryStyle.emoji('🎭', Color(0xfff59e0b)),
      'Food & Drinks' => const _CategoryStyle.emoji('🍷', Color(0xffef4444)),
      'Tech' => const _CategoryStyle.emoji('💻', Color(0xff3b82f6)),
      'Comedy' => const _CategoryStyle.emoji('😂', Color(0xfff97316)),
      'Networking' => const _CategoryStyle.emoji('🤝', Color(0xff14b8a6)),
      _ => community
          ? const _CategoryStyle.emoji('✨', Color(0xff4ea3ff))
          : const _CategoryStyle.icon(Icons.calendar_today_outlined, Color(0xff64748b)),
    };

/// "🎵 Music Concert", or just "Music Concert" when [style] has no emoji —
/// the true fallback style carries an [IconData] instead (see _CategoryStyle
/// and _EventThumb), which can't be spliced into a plain Text string, so
/// these inline badges drop the glyph entirely rather than interpolating a
/// null straight into the label.
String _badgeLabel(_CategoryStyle style, String label) =>
    style.emoji != null ? '${style.emoji} $label' : label;

String _categoryText(BuildContext context, EventItem e) {
  final l10n = AppLocalizations.of(context);
  if (e.category.isNotEmpty) return _categoryLabel(e.category, l10n);
  return e.eventType == 'community' ? l10n.eventsCommunityBadge : l10n.eventsOfficialBadge;
}

// ── Shared parts ─────────────────────────────────────────────────────────────

/// The event's picture, or — when it has none — its category's colour with
/// the category's emoji, so a list of mixed events never shows a grey hole.
class _EventThumb extends StatelessWidget {
  const _EventThumb({required this.event, this.emojiSize = 34});

  final EventItem event;
  final double emojiSize;

  @override
  Widget build(BuildContext context) {
    final style = _styleFor(event);
    final placeholder = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            style.color,
            Color.lerp(style.color, Colors.black, 0.55)!,
          ],
        ),
      ),
      child: Center(
        child: style.icon != null
            ? Icon(style.icon, size: emojiSize, color: Colors.white.withValues(alpha: 0.9))
            : Text(style.emoji!, style: TextStyle(fontSize: emojiSize)),
      ),
    );
    if (event.imageUrl.isEmpty) return placeholder;
    return Stack(
      fit: StackFit.expand,
      children: [
        placeholder,
        _EventMedia(url: event.imageUrl),
      ],
    );
  }
}

/// A calendar-page badge: the month over the day.
class _DateBadge extends StatelessWidget {
  const _DateBadge({required this.date, this.accent = const Color(0xffff3b30)});

  final DateTime date;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 50,
      padding: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        boxShadow: const [
          BoxShadow(color: Color(0x40000000), blurRadius: 12, offset: Offset(0, 4)),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            _monthBadge(context, date),
            style: TextStyle(
              color: accent,
              fontSize: 11,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.6,
              height: 1.1,
            ),
          ),
          Text(
            '${date.day}',
            style: const TextStyle(
              color: Colors.black,
              fontSize: 22,
              fontWeight: FontWeight.w800,
              height: 1.1,
            ),
          ),
        ],
      ),
    );
  }
}

/// Emoji + category, on a frosted pill — for laying over a picture.
class _CategoryTag extends StatelessWidget {
  const _CategoryTag({required this.event});

  final EventItem event;

  @override
  Widget build(BuildContext context) {
    final style = _styleFor(event);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white.withValues(alpha: 0.18)),
      ),
      child: Text(
        _badgeLabel(style, _categoryText(context, event)),
        style: const TextStyle(
          color: Colors.white,
          fontSize: 12,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _GoingLabel extends StatelessWidget {
  const _GoingLabel({required this.event, required this.color, this.fontSize = 12.5});

  final EventItem event;
  final Color color;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    if (event.isAttending) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.check_circle_rounded, size: fontSize + 2, color: const Color(0xff22c55e)),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              event.attendees > 1
                  ? '${l10n.eventsYoureGoing} · ${l10n.eventsGoing(event.attendees)}'
                  : l10n.eventsYoureGoing,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: const Color(0xff22c55e),
                fontSize: fontSize,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.people_outline_rounded, size: fontSize + 2, color: color),
        const SizedBox(width: 4),
        Flexible(
          child: Text(
            l10n.eventsGoing(event.attendees),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: color, fontSize: fontSize, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
  }
}

// ── Featured carousel ────────────────────────────────────────────────────────

class _FeaturedCarousel extends StatefulWidget {
  const _FeaturedCarousel({required this.events, required this.onOpen});

  final List<EventItem> events;
  final ValueChanged<EventItem> onOpen;

  @override
  State<_FeaturedCarousel> createState() => _FeaturedCarouselState();
}

class _FeaturedCarouselState extends State<_FeaturedCarousel> {
  final _controller = PageController(viewportFraction: 0.86);
  int _page = 0;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final width = MediaQuery.sizeOf(context).width;
    final height = (width * 0.86 * 1.18).clamp(320.0, 470.0);
    return Column(
      children: [
        SizedBox(
          height: height,
          child: PageView.builder(
            controller: _controller,
            padEnds: false,
            itemCount: widget.events.length,
            onPageChanged: (i) => setState(() => _page = i),
            itemBuilder: (context, i) => Padding(
              padding: EdgeInsets.only(left: i == 0 ? 16 : 6, right: 6),
              child: _FeaturedCard(
                event: widget.events[i],
                onTap: () => widget.onOpen(widget.events[i]),
              ),
            ),
          ),
        ),
        if (widget.events.length > 1) ...[
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (var i = 0; i < widget.events.length; i++)
                AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  margin: const EdgeInsets.symmetric(horizontal: 3),
                  width: i == _page ? 18 : 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: i == _page
                        ? (isLight ? Colors.black : Colors.white)
                        : (isLight ? const Color(0xffd0d5dc) : const Color(0xff3a3a3a)),
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }
}

class _FeaturedCard extends StatelessWidget {
  const _FeaturedCard({required this.event, required this.onTap});

  final EventItem event;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final start = _eventStart(event);
    final style = _styleFor(event);
    final place = event.location.isEmpty ? event.city : _venueOf(event.location);
    return GestureDetector(
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(26),
          boxShadow: [
            BoxShadow(
              color: style.color.withValues(alpha: 0.28),
              blurRadius: 24,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(26),
          child: Stack(
            fit: StackFit.expand,
            children: [
              _EventThumb(event: event, emojiSize: 72),
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    stops: [0, 0.5, 1],
                    colors: [Color(0xe6000000), Color(0x33000000), Color(0x00000000)],
                  ),
                ),
              ),
              Positioned(
                top: 14,
                left: 14,
                child: start == null ? const SizedBox.shrink() : _DateBadge(date: start, accent: style.color),
              ),
              Positioned(top: 14, right: 14, child: _CategoryTag(event: event)),
              Positioned(
                left: 18,
                right: 18,
                bottom: 18,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      event.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 24,
                        fontWeight: FontWeight.w800,
                        height: 1.15,
                        letterSpacing: -0.3,
                      ),
                    ),
                    const SizedBox(height: 8),
                    _IconLine(icon: Icons.location_on_rounded, text: place),
                    if (start != null) ...[
                      const SizedBox(height: 4),
                      _IconLine(icon: Icons.access_time_rounded, text: _shortWhen(context, start)),
                    ],
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        if (event.attendees > 0 || event.isAttending)
                          Flexible(
                            child: _GoingLabel(
                              event: event,
                              color: Colors.white.withValues(alpha: 0.85),
                              fontSize: 13,
                            ),
                          ),
                        if (event.hasTickets && event.ticketsUrl.isNotEmpty) ...[
                          const SizedBox(width: 10),
                          const Spacer(),
                          GestureDetector(
                            onTap: () => _openUrl(event.ticketsUrl),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Text(
                                AppLocalizations.of(context).eventsTickets,
                                style: const TextStyle(
                                  color: Colors.black,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _IconLine extends StatelessWidget {
  const _IconLine({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 15, color: Colors.white.withValues(alpha: 0.8)),
        const SizedBox(width: 5),
        Expanded(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.88),
              fontSize: 13.5,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ],
    );
  }
}

/// The venue part of a stored location ("lat,lon|Venue, street, area") —
/// just "Venue", which is what fits on a card.
String _venueOf(String location) {
  var shown = _locationDisplay(location);
  final comma = shown.indexOf(',');
  if (comma > 0) shown = shown.substring(0, comma);
  // "Μέγαρο Μουσικής Αθηνών – Αίθουσα Χρήστος Λαμπράκης" → the building.
  final dash = shown.indexOf(' – ');
  if (dash > 0) shown = shown.substring(0, dash);
  return shown.trim();
}

// ── Agenda ───────────────────────────────────────────────────────────────────

class _DayHeading extends StatelessWidget {
  const _DayHeading({required this.text, required this.isToday, required this.count});

  final String text;
  final bool isToday;
  final int count;

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 22, 16, 6),
      child: Row(
        children: [
          if (isToday) ...[
            Container(
              width: 8,
              height: 8,
              decoration: const BoxDecoration(color: Color(0xffff3b30), shape: BoxShape.circle),
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                color: isLight ? Colors.black : Colors.white,
                fontSize: 17,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.2,
              ),
            ),
          ),
          Text(
            '$count',
            style: TextStyle(
              color: isLight ? const Color(0xff8b95a3) : const Color(0xff6f6f6f),
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

class _EventRow extends StatelessWidget {
  const _EventRow({super.key, required this.event, required this.onTap, this.dimmed = false});

  final EventItem event;
  final VoidCallback onTap;
  final bool dimmed;

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final style = _styleFor(event);
    final start = _eventStart(event);
    final muted = isLight ? const Color(0xff6b7280) : const Color(0xff9c9c9c);
    final place = event.location.isEmpty ? event.city : _venueOf(event.location);
    final meta = [
      if (start != null && _hasClockTime(start)) _clock(start),
      place,
    ].join(' · ');

    return Opacity(
      opacity: dimmed ? 0.55 : 1,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              SizedBox(
                width: 92,
                height: 92,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: _EventThumb(event: event, emojiSize: 32),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _badgeLabel(style, _caps(_categoryText(context, event))),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: style.color,
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.5,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      event.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: isLight ? Colors.black : Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      meta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: muted, fontSize: 13),
                    ),
                    if (event.attendees > 0 || event.isAttending) ...[
                      const SizedBox(height: 6),
                      _GoingLabel(event: event, color: muted),
                    ] else if (event.hasTickets && event.ticketsUrl.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          Icon(Icons.link_rounded, size: 14, color: muted),
                          const SizedBox(width: 4),
                          Flexible(
                            child: Text(
                              '${AppLocalizations.of(context).eventsTickets} · ${_siteName(event.ticketsUrl)}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: muted, fontSize: 12.5, fontWeight: FontWeight.w600),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ── Filters ──────────────────────────────────────────────────────────────────

enum _When { anytime, today, weekend, week, month }

String _whenLabel(BuildContext context, _When w) {
  final l10n = AppLocalizations.of(context);
  return switch (w) {
    _When.anytime => l10n.eventsWhenAnytime,
    _When.today => l10n.eventsWhenToday,
    _When.weekend => l10n.eventsWhenWeekend,
    _When.week => l10n.eventsWhenWeek,
    _When.month => l10n.eventsWhenMonth,
  };
}

/// Whether [day] falls in [w], counted from [today].
bool _inWindow(_When w, DateTime day, DateTime today) {
  switch (w) {
    case _When.anytime:
      return true;
    case _When.today:
      return day == today;
    case _When.weekend:
      // The coming Friday to Sunday — or what is left of it, from Friday on.
      final friday = today.weekday >= DateTime.friday
          ? today.subtract(Duration(days: today.weekday - DateTime.friday))
          : today.add(Duration(days: DateTime.friday - today.weekday));
      final sunday = friday.add(const Duration(days: 2));
      return !day.isBefore(friday) && !day.isAfter(sunday);
    case _When.week:
      return day.isBefore(today.add(const Duration(days: 7)));
    case _When.month:
      return day.isBefore(today.add(const Duration(days: 31)));
  }
}

class _ChipRow extends StatelessWidget {
  const _ChipRow({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 38,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: children.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (_, i) => children[i],
      ),
    );
  }
}

class _FilterChip extends StatelessWidget {
  const _FilterChip({required this.label, required this.selected, required this.onTap, this.accent});

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final fill = selected
        ? (accent ?? (isLight ? Colors.black : Colors.white))
        : (isLight ? const Color(0xfff2f4f7) : const Color(0xff161616));
    final ink = selected
        ? (accent != null ? Colors.white : (isLight ? Colors.white : Colors.black))
        : (isLight ? Colors.black : Colors.white);
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: fill,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: selected
                ? Colors.transparent
                : (isLight ? const Color(0xffe3e7ec) : const Color(0xff262626)),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: ink,
            fontSize: 13,
            fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

class _SegmentedTabs extends StatelessWidget {
  const _SegmentedTabs({required this.labels, required this.selected, required this.onSelect});

  final List<String> labels;
  final int selected;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: isLight ? const Color(0xfff2f4f7) : const Color(0xff161616),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          for (var i = 0; i < labels.length; i++)
            Expanded(
              child: GestureDetector(
                onTap: () => onSelect(i),
                behavior: HitTestBehavior.opaque,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  padding: const EdgeInsets.symmetric(vertical: 9),
                  decoration: BoxDecoration(
                    color: i == selected
                        ? (isLight ? Colors.white : const Color(0xff2a2a2a))
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(10),
                    boxShadow: i == selected && isLight
                        ? const [BoxShadow(color: Color(0x14000000), blurRadius: 6, offset: Offset(0, 2))]
                        : null,
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    labels[i],
                    style: TextStyle(
                      color: isLight ? Colors.black : Colors.white,
                      fontSize: 14,
                      fontWeight: i == selected ? FontWeight.w800 : FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// ── Loading and empty ────────────────────────────────────────────────────────

class _EventsSkeleton extends StatefulWidget {
  const _EventsSkeleton();

  @override
  State<_EventsSkeleton> createState() => _EventsSkeletonState();
}

class _EventsSkeletonState extends State<_EventsSkeleton> with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final base = isLight ? const Color(0xffeef0f3) : const Color(0xff161616);
    Widget block(double w, double h, double r) => Container(
          width: w,
          height: h,
          decoration: BoxDecoration(color: base, borderRadius: BorderRadius.circular(r)),
        );
    return FadeTransition(
      opacity: Tween(begin: 0.45, end: 1.0).animate(_pulse),
      child: ListView(
        physics: const NeverScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
        children: [
          block(double.infinity, 360, 26),
          const SizedBox(height: 28),
          for (var i = 0; i < 4; i++) ...[
            Row(
              children: [
                block(92, 92, 18),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      block(80, 10, 5),
                      const SizedBox(height: 10),
                      block(double.infinity, 14, 7),
                      const SizedBox(height: 8),
                      block(140, 12, 6),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
          ],
        ],
      ),
    );
  }
}

class _EventsEmpty extends StatelessWidget {
  const _EventsEmpty({required this.title, required this.body, this.onCreate});

  final String title;
  final String body;
  final VoidCallback? onCreate;

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    return Padding(
      padding: const EdgeInsets.fromLTRB(32, 56, 32, 32),
      child: Column(
        children: [
          const Text('🎟️', style: TextStyle(fontSize: 56)),
          const SizedBox(height: 14),
          Text(
            title,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: isLight ? Colors.black : Colors.white,
              fontSize: 19,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            body,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: isLight ? const Color(0xff6b7280) : const Color(0xff9c9c9c),
              fontSize: 14,
              height: 1.4,
            ),
          ),
          if (onCreate != null) ...[
            const SizedBox(height: 18),
            FilledButton.icon(
              onPressed: onCreate,
              icon: const Icon(Icons.add_rounded, size: 18),
              label: Text(AppLocalizations.of(context).createEvent),
              style: FilledButton.styleFrom(
                backgroundColor: isLight ? Colors.black : Colors.white,
                foregroundColor: isLight ? Colors.white : Colors.black,
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// "Σάββατο 25 Οκτωβρίου 2026 · 21:00" — the full form, for the detail sheet.
String _longWhen(BuildContext context, DateTime d) {
  final en = _isEnglish(context);
  final date = en
      ? '${_kEnWeekdaysLong[d.weekday - 1]} ${d.day} ${_kEnMonthsLong[d.month - 1]} ${d.year}'
      : '${_kElWeekdaysLong[d.weekday - 1]} ${d.day} ${_kElMonthsLong[d.month - 1]} ${d.year}';
  return _hasClockTime(d) ? '$date · ${_clock(d)}' : date;
}

/// "ticketmaster.gr" for a long ticketing link — what a person recognises.
String _siteName(String url) {
  final uri = Uri.tryParse(url.startsWith('http') ? url : 'https://$url');
  final host = uri?.host ?? '';
  if (host.isEmpty) return url;
  return host.startsWith('www.') ? host.substring(4) : host;
}
