/// Schema v12: which SIM sent each text ("SIM 1 · MTN NG"), so sending can
/// be tracked per SIM. On the attempt, and on the recipient for its latest one.
const schemaV12 = <String>[
  'ALTER TABLE send_attempts ADD COLUMN sim TEXT',
  'ALTER TABLE campaign_recipients ADD COLUMN last_sim TEXT',
];
