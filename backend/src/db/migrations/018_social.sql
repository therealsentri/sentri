-- v93: social layer from the reference app — where accepted contacts last
-- popped up, and their exercise progress for the friends' leaderboard.
CREATE TABLE IF NOT EXISTS user_presence (
  user_id TEXT PRIMARY KEY,
  lat DOUBLE PRECISION NOT NULL,
  lon DOUBLE PRECISION NOT NULL,
  seen_at BIGINT NOT NULL,
  message TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS user_progress (
  user_id TEXT PRIMARY KEY,
  week_km DOUBLE PRECISION NOT NULL DEFAULT 0,
  month_km DOUBLE PRECISION NOT NULL DEFAULT 0,
  year_km DOUBLE PRECISION NOT NULL DEFAULT 0,
  steps BIGINT NOT NULL DEFAULT 0,
  badges TEXT NOT NULL DEFAULT '[]',
  updated_at BIGINT NOT NULL
);
