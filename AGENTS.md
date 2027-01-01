# Repository conventions

Before starting each task, fetch, read, and follow the latest
[shared conventions](https://gist.githubusercontent.com/joshuay03/45a334b81fd4a7293bd8bb6ca27f902a/raw/AGENTS.md).
If you cannot fetch them, tell the user.

Prefer `atomic-ruby`'s CAS-based queues and synchronisation in server internals. Use mutex-backed alternatives only
when their semantics justify them, and avoid busy-spinning across blocking operations.
