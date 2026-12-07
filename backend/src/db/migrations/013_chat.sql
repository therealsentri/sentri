-- v85: chatting between emergency contacts who both have the app.
-- The server is the store-and-forward post office: a message written while the
-- RECIPIENT has no data is kept here and lands on their phone the moment their
-- phone next connects (or on their next app open). Bodies are encrypted at
-- rest like every other personal field.
CREATE TABLE chat_messages (
  id            UUID PRIMARY KEY,
  sender_id     UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  recipient_id  UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  body_enc      BYTEA NOT NULL,
  created_at    BIGINT NOT NULL,
  delivered_at  BIGINT,
  read_at       BIGINT,
  purge_after   BIGINT NOT NULL
);
-- Each conversation is the pair of users; both directions are read often.
CREATE INDEX chat_messages_pair_idx ON chat_messages (sender_id, recipient_id, created_at);
CREATE INDEX chat_messages_pair_rev_idx ON chat_messages (recipient_id, sender_id, created_at);
CREATE INDEX chat_messages_purge_idx ON chat_messages (purge_after);
