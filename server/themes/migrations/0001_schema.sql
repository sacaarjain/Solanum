-- Solanum's themes marketplace. Applied with `wrangler d1 migrations apply solanum-themes`.

-- Every theme, in review or not. Its files are in R2: pending/<id>/… until approved, then public/<id>/….
CREATE TABLE themes (
  id TEXT PRIMARY KEY,                 -- its name as a slug, made unique: "hyper-light", "hyper-light-2"
  status TEXT NOT NULL,                -- pending, approved, rejected, removed
  replaces TEXT,                       -- a pending update: the approved theme (the same owner's) it replaces
  name TEXT NOT NULL,
  author TEXT NOT NULL DEFAULT '',
  description TEXT NOT NULL DEFAULT '',
  meta TEXT NOT NULL,                  -- the list's colors and file names, as JSON
  owner_id INTEGER NOT NULL,           -- GitHub user id (0 for themes imported from the old repository)
  owner_login TEXT NOT NULL,
  bytes INTEGER NOT NULL,
  likes INTEGER NOT NULL DEFAULT 0,
  installs INTEGER NOT NULL DEFAULT 0,
  reports INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL,         -- seconds
  reviewed_at INTEGER,
  review_note TEXT NOT NULL DEFAULT ''
);
CREATE INDEX themes_status ON themes (status, likes DESC);
CREATE INDEX themes_owner ON themes (owner_id);

CREATE TABLE likes (
  theme_id TEXT NOT NULL,
  user_id INTEGER NOT NULL,
  PRIMARY KEY (theme_id, user_id)
);

-- One install a day for each address (hashed with the secret, never stored as it is).
CREATE TABLE installs (
  theme_id TEXT NOT NULL,
  who TEXT NOT NULL,
  day INTEGER NOT NULL,
  PRIMARY KEY (theme_id, who, day)
);

CREATE TABLE reports (
  theme_id TEXT NOT NULL,
  who TEXT NOT NULL,                   -- "u:<GitHub id>" or "ip:<hash>"
  reason TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (theme_id, who)
);

-- Uploads and reports, for the rate limits.
CREATE TABLE events (
  kind TEXT NOT NULL,                  -- upload, report
  who TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE INDEX events_who ON events (kind, who, created_at);

CREATE TABLE bans (
  github_id INTEGER PRIMARY KEY,
  login TEXT NOT NULL,
  reason TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL
);
