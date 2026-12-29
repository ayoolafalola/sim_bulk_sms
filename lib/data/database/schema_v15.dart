/// v15: campaigns of texts that can't wait behind others (Contacts++'s own
/// sign-in codes and urgent texts). They go between a campaign's texts and may
/// use the part of the send limits kept for them.
const schemaV15 = <String>[
  'ALTER TABLE campaigns ADD COLUMN priority INTEGER NOT NULL DEFAULT 0',
  "UPDATE campaigns SET priority = 1 WHERE signature_off = 1 "
      "AND name IN ('API · Sign-in codes', 'API · Support sign-in codes')",
];
