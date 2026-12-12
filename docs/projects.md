# Projects in Azel

Open **Sessions** with F1. Choose **New project** to create a collection. Use
the menu beside a chat to move it into a project or remove it. Use the ↑ and ↓ buttons beside a project to reorder it, or select
the project and press `[` or `]`. Open **…** or press `.` for project settings.
Here you can rename the project, pick a color, edit its directories, or delete it. Deleting a project leaves its chats in Sessions.
Moving a chat while a turn is running takes effect immediately.

Projects and Recents mark each chat with ◆ for Codex or ✳ for Claude Code. A spinner beside
the project name shows when a member chat is running, even while collapsed.
Recents orders chats by the last user message, with unsent drafts below them.

Each harness keeps its
own transcript, permissions, and session history. Archiving a Codex chat also
archives it in Codex Desktop. Claude Code archive status is local to Azel.
Restoring a chat brings it back into its project.

## Automatic chat titles

For a new Codex or Claude Code chat, Azel shows the opening message while
the same harness generates a short title in the background. This uses one
extra model request with up to 960 characters of the opening text. The title
is saved with the chat. If generation fails, the message preview stays in place.

Azel skips existing chats, forks, temporary chats, and chats you name yourself.
Antigravity supplies its own titles. To turn off generation for new Codex and
Claude Code chats, disable **Automatic chat titles** in **Settings → Configuration**
on macOS or **Settings → Appearance** in the terminal. Each app remembers its
own preference.

## Working directories

A project can be a collection with no directories. To set launch defaults,
choose **+ Add directory**, type an absolute path, and press Enter. Click a path
to edit it in place, or click its **x** to remove it. The first directory is the working directory for a new
chat. Additional directories are available to harnesses that support them.
Moving or resuming a chat preserves its own workspace. Forks inherit the
parent's project, and switching harnesses on an unsent draft keeps its project.

## Storage and connections

Azel stores project names, order, colors, directories,
chat references, and import history in `~/.azel/projects.db`. Set `AZEL_HOME`
to an absolute directory to use another catalog. All Azel instances using
the same home share its project list. To back it up while Azel is running,
use SQLite's backup command, for example:

    sqlite3 "$HOME/.azel/projects.db" ".backup azel-projects-backup.db"

Each chat reference identifies its harness, its source, and its native session
ID. Switching Codex homes can change which chats are visible in a project.
For a remote Codex connection, set `AZEL_REMOTE_SOURCE` to a stable name for
the remote machine. Use the same name when reconnecting through another
tunnel and distinct names for different machines. Azel also uses the server's
reported Codex home to distinguish stores on that machine. Claude Code runs
locally. Workspace directories belong to the execution host. When only another
host has directories for a project, Azel asks where to start the chat.

## Importing existing organization

In Sessions, choose **Import existing projects**. Azel previews the projects,
assignments, and unresolved entries for the connected Codex source. Confirm
to copy that snapshot. It includes empty projects, active and archived Codex
chats, and resolvable legacy Claude Code assignments for a local Codex home.
Unresolved references are skipped and can be retried after their source is
available. To import another source, connect to it and repeat.

The importer reads the native projects and leaves them intact. Later edits
made in Azel stay in its catalog. Repeating the import can add newly discovered
projects and assignments, and preserves moves, removals, and deleted projects.
Azel installations that include this feature open the same versioned catalog
after an upgrade. Earlier builds show their original project organization.
