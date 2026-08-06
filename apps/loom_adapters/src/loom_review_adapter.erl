-module(loom_review_adapter).

-callback review(map(), map()) -> {ok, map()} | {error, term()}.
