CREATE TABLE projects (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    position INTEGER NOT NULL,
    metadata TEXT NOT NULL
);
CREATE TABLE roots (
    project TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
    host TEXT NOT NULL,
    paths TEXT NOT NULL,
    PRIMARY KEY (project, host)
);
-- A source is a particular harness store. The same native ID can exist in two copies.
CREATE TABLE members (
    source TEXT NOT NULL,
    session TEXT NOT NULL,
    project TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
    PRIMARY KEY (source, session)
);
CREATE INDEX members_by_project ON members(project, source);
-- Keep import history even after local removal, reassignment, or project deletion.
CREATE TABLE imported_projects (
    source TEXT NOT NULL,
    native TEXT NOT NULL,
    local TEXT NOT NULL,
    PRIMARY KEY (source, native)
);
CREATE TABLE imported_members (
    source TEXT NOT NULL,
    session TEXT NOT NULL,
    PRIMARY KEY (source, session)
);
PRAGMA user_version = 1;
