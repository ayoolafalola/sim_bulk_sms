/// Schema v11: campaigns of Comeriver's own texts (Contacts++ receipts,
/// invitations, codes sent from its business phone) go without the free
/// app's signature. Only Contacts++ sets this, per relayed batch.
const schemaV11 = <String>[
  'ALTER TABLE campaigns ADD COLUMN signature_off INTEGER NOT NULL DEFAULT 0',
];
