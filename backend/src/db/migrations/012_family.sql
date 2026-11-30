-- v71: the people a Family subscriber paid for. Members inherit the owner's
-- premium entitlement until it expires; only the owner can add or remove them.
CREATE TABLE IF NOT EXISTS family_members (
  owner_id  UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  member_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (owner_id, member_id),
  CHECK (owner_id <> member_id)
);
CREATE INDEX IF NOT EXISTS family_member_lookup ON family_members(member_id);
