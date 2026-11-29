# CLAUDE.md

- Memcpy and every other form of memory copying are banned in this project. Pass pointers and swap them.
- Mutexes and atomics are only allowed where they already exist or where the human has agreed to them beforehand. Never add a new lock or atomic without permission.
- Never change how long a lock is held without a request or permission from the human.
