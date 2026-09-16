# Repository conventions

Keep response formatting in the shared health module. Routes dispatch to that module;
they must not duplicate its encoding or status policy. Preserve existing response
bytes and add unittest coverage when exposing a new route. Use no extra dependencies.
