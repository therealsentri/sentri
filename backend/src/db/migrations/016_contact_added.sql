-- v91: "someone added you as their emergency contact" alert. Fires the moment a
-- registered user is added, so the person can accept or decline right away.
ALTER TABLE inbox_items DROP CONSTRAINT IF EXISTS inbox_items_kind_check;
ALTER TABLE inbox_items ADD CONSTRAINT inbox_items_kind_check
  CHECK (kind IN ('sos','duress','offline','low_battery','test','share_start','share_stop','health_alert','contact_added'));
