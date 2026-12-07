/// Schema v13: the SIM chosen for a campaign's texts when it was made on the
/// web: "all" (every SIM in turn), a slot ("2"), or null for Send settings.
const schemaV13 = <String>[
  'ALTER TABLE campaigns ADD COLUMN sim_choice TEXT',
];
