# Ziggy test failures

Run with `zig build test --summary all` in `../ziggy`. The default optimize mode is Debug. Last run: 2026-12-03.

## Results

| Suite | Total | Passed | Skipped | Failed | Error logs |
| --- | --- | --- | --- | --- | --- |
| core | 523 | 522 | 1 | 0 | 79, from 46 tests |
| test app backend | 60 | 60 | 0 | 0 | 29, from 18 tests |
| template backend | 16 | 16 | 0 | 0 | 7, from 3 tests |
| log | 31 | 30 | 1 | 0 | 0 |
| utils | 109 | 109 | 0 | 0 | 0 |
| config-state | 90 | 90 | 0 | 0 | 0 |
| native linux | 22 | 22 | 0 | 0 | 0 |
| dev | 37 | 37 | 0 | 0 | 0 |
| native windows | 41 | 41 | 0 | 0 | 0 |

`Build Summary: 25/29 steps succeeded (3 failed); 851/853 tests passed (2 skipped)`.

No test failed on an assertion. The three failing steps are the core, test app and template test programs, which exit non-zero because tests log errors: the leaked allocations below.

## After removing the handler wrappers

`wrapNamed` and `wrapTask` are gone. Every message handler now has one signature and parses its own payload with `ziggy.core.parsePayload`, returning `ziggy.core.HandlerOutcome`. Every task handler parses its own payload and returns its result as JSON text. There is no response allocator: handlers allocate results and parsed payloads with the allocator they are given, and those allocations are currently not freed. That is the source of the leaks below.

## Failing tests

### core (46)

- sendMessage passes the message on and returns before its handler has run
- a native dialog is shown through the native app's callback with the title and kind
- a test's paths for the next dialog are used once and then the native app's dialog is shown
- second paths for the next dialog replace the first
- a message reaches the handler for its name with its data parsed into the handler's request, and the response is the returned struct
- a field the request gives a default, or that is optional, may be left out, and a field the request does not have is ignored
- data with a required field missing is InvalidMessageData naming the field, and the handler does not run
- data with a field of the wrong type is InvalidMessageData naming the field, and the handler does not run
- data that is not an object, for a request that is a struct, is InvalidMessageData
- a request that is not a struct is parsed too, and data that does not fit it is InvalidMessageData
- data that does not fit a message sent with no id is a core-error event
- a handler that returns nothing answers a message with an id with null
- a handler that returns Response .now is answered at once with the value
- a handler that returns Response .task is answered with the task's result
- a handler that sends its response later through its reply, from another thread, gets it sent only once
- a reply that fails gives the message an error response
- a response through the reply and another by what the handler returns is reported as a core-error event, not a second response
- a handler that returns .later and never answers is reported as a core-error event when the core stops
- a reply that never sends a response is reported as a core-error event when the core stops
- a task and a queue handler see the config and state paths
- awaitTask returns the result of one child and a failed child is returned as a failure
- runChild runs children one after another and returns each one's completion
- a task has the native app do something only the platform can do, and gets its result
- a task is told why the native app could not do the native call
- a task's native caller reaches the native app through the native call callback
- a task has no native caller when the native app gave no native call callback
- a task's data is parsed into its payload type and its result turned into JSON, and data that does not fit fails the task
- a task's request to the native app reaches the main thread's handler, and the task gets its response
- a child a task queues runs, and its end goes back to the worker of the task that queued it
- the completion callback gets the task's type, input, status and outputs, and stops after it is unsubscribed
- event callbacks get the events of a type, and every event
- drainMessages hands the pool the messages already sent without waiting for more
- an app message the app declares is handled, and a name it does not declare is UnknownMessageName
- an app message declared under a system message's name is an app message, and the system message is still Ziggy's
- a worker takes the next task as soon as the one it is running finishes
- a task that fails still hands the slot to the next task
- cancelTasks drops the waiting tasks of the cancelled source and leaves other sources alone
- a task cancelled while it runs still reports its result, and its waiter was already given none
- shutdown drops the tasks still waiting for a slot
- shutdown while a task is running resolves a waiter and the task still finishes
- onTaskEvent delivers only events of the registered type, in order, before awaitTask returns
- onAnyTaskEvent delivers every event of a tracked task, whatever its type, in order
- onAnyTaskEvent callbacks receive nothing after shutdown
- callbacks that fail are logged and the other callbacks still run
- unsubscribing leaves the other callbacks, and unsubscribing twice does nothing
- a handler written against the task queue runs on a worker, sends events and returns its outputs

### test app backend (18)

- payload-stats reports the length and checksum of a multi-megabyte payload
- payload-stats counts the bytes of text with non-ASCII characters
- payload-stats without text is an error reply
- file-roundtrip writes a file in the data directory and reads it back
- file-roundtrip without text is an error reply
- cancelling hello-long stops it early and its children are cancelled
- queue-from-app queues a task from the app's code, tells the UI with an app event, and the task runs
- queue-from-app and cancel-from-app without a source are error replies
- cancel-from-app cancels, from the app's code, a task the UI queued
- run-in-turn runs its children one after another and reports how each ended
- run-in-turn stops starting children once it is cancelled
- pick-files asks for an open dialog with the title and replies with the paths
- pick-files with no title uses a default one
- pick-folder asks for a folder dialog with the title from the options and replies with one path
- pick-folder with no options uses a default title
- pick-file is a save dialog with the suggested name and replies with one path
- a cancelled dialog is a reply of null
- a native app with no dialog callback gives an error reply naming what is missing

### template backend (3)

- the hello-world message is answered with a greeting for the name it sent
- a hello-world message with no name is refused as InvalidMessageData naming the field
- the template writes its two log files in its data directory, with its header and footer, the lines its hello world code logs and none of another thread's lines

## Leak call sites seen in the latest run

The frame that called the allocation, newest first.

```
hello-world.zig:50            helloWorldHandler (log line)
hello-world.zig:52            helloWorldHandler (greeting)
core handlers.zig:204         parsePayload (process arguments)
core handlers.zig:240         describeInvalidData
test app handlers.zig:88      payloadStatsHandler (parsed payload)
test app handlers.zig:234     queueFromAppHandler (task id)
test app handlers.zig:956     pickFolderMessageHandler (task input)
test app handlers.zig:990     pickFilesMessageHandler (task input)
```

Every leak in the run points into `ziggy.core.parsePayload`, `describeInvalidData` or a handler's own result. Paths are relative to each file's own location: `apps/ziggy-template/backend/src/lib/`, `packages/ziggy/core/src/lib/`, and `apps/ziggy-test-app/backend/src/lib/`.
