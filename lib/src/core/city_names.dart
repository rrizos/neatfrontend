import 'locale_state.dart';

/// English display names for the Greek city identifiers used everywhere
/// else in the app — API params, `CityConfig` matching, the grammar maps in
/// locked_cities.dart, `greece_cities.dart`'s pin data. That underlying
/// identifier is always the Greek name and must never change; this table
/// only decides what gets *drawn on screen* when the UI language is English.
///
/// Covers every city in `greeceCities` (greece_cities.dart). Established
/// English exonyms where one exists (Athens, Corfu, Rhodes, ...); a plain
/// Latin-script transliteration for the smaller towns that don't have one.
const Map<String, String> kCityNameEn = {
  'Άργος': 'Argos',
  'Άρτα': 'Arta',
  'Έδεσσα': 'Edessa',
  'Αίγινα': 'Aegina',
  'Αίγιο': 'Aigio',
  'Αγρίνιο': 'Agrinio',
  'Αθήνα': 'Athens',
  'Αλεξανδρούπολη': 'Alexandroupoli',
  'Αλμυρός': 'Almyros',
  'Αμαλιάδα': 'Amaliada',
  'Βέροια': 'Veroia',
  'Βόλος': 'Volos',
  'Γιαννιτσά': 'Giannitsa',
  'Γρεβενά': 'Grevena',
  'Διδυμότειχο': 'Didymoteicho',
  'Δράμα': 'Drama',
  'Ελασσόνα': 'Elassona',
  'Ζάκυνθος': 'Zakynthos',
  'Ηράκλειο': 'Heraklion',
  'Θήβα': 'Thebes',
  'Θεσσαλονίκη': 'Thessaloniki',
  'Ιωάννινα': 'Ioannina',
  'Κάλυμνος': 'Kalymnos',
  'Κάρπαθος': 'Karpathos',
  'Κέρκυρα': 'Corfu',
  'Καβάλα': 'Kavala',
  'Καλαμάτα': 'Kalamata',
  'Καλαμπάκα': 'Kalampaka',
  'Καρδίτσα': 'Karditsa',
  'Καστοριά': 'Kastoria',
  'Κατερίνη': 'Katerini',
  'Κεφαλονιά': 'Kefalonia',
  'Κιλκίς': 'Kilkis',
  'Κοζάνη': 'Kozani',
  'Κομοτηνή': 'Komotini',
  'Κως': 'Kos',
  'Κόρινθος': 'Corinth',
  'Λάρισα': 'Larissa',
  'Λέρος': 'Leros',
  'Λέσβος': 'Lesvos',
  'Λαμία': 'Lamia',
  'Λευκάδα': 'Lefkada',
  'Λιβαδειά': 'Livadeia',
  'Μέγαρα': 'Megara',
  'Μήλος': 'Milos',
  'Μεσολόγγι': 'Mesolongi',
  'Μύκονος': 'Mykonos',
  'Νάξος': 'Naxos',
  'Νάουσα': 'Naousa',
  'Ναύπακτος': 'Nafpaktos',
  'Ναύπλιο': 'Nafplio',
  'Ξάνθη': 'Xanthi',
  'Ορεστιάδα': 'Orestiada',
  'Πάργα': 'Parga',
  'Πάρος': 'Paros',
  'Πάτρα': 'Patras',
  'Πέλλα': 'Pella',
  'Πολύκαστρο': 'Polykastro',
  'Πρέβεζα': 'Preveza',
  'Πτολεμαΐδα': 'Ptolemaida',
  'Πύργος': 'Pyrgos',
  'Ρέθυμνο': 'Rethymno',
  'Ρόδος': 'Rhodes',
  'Σάμος': 'Samos',
  'Σέρρες': 'Serres',
  'Σαντορίνη': 'Santorini',
  'Σπάρτη': 'Sparta',
  'Σύρος': 'Syros',
  'Τρίκαλα': 'Trikala',
  'Τρίπολη': 'Tripoli',
  'Τύρναβος': 'Tyrnavos',
  'Φάρσαλα': 'Farsala',
  'Φλώρινα': 'Florina',
  'Χίος': 'Chios',
  'Χαλκίδα': 'Chalkida',
  'Χανιά': 'Chania',
};

/// The city name to put on screen for the current locale — unchanged in
/// Greek, its English form (table above) in English, falling back to the
/// Greek name itself for anything missing from the table (e.g. a user whose
/// city value doesn't match a known pin, rather than rendering blank).
///
/// [greekName] must stay whatever the rest of the app already uses it for —
/// this never changes what is sent back to the API or matched against
/// CityConfig/locked_cities.dart, only what gets drawn.
String cityDisplayName(String greekName) {
  if (!isEnglishLocale) return greekName;
  return kCityNameEn[greekName] ?? greekName;
}
