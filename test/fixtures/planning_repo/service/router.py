from service.health import status_reply


def route(path, state="ready"):
    if path == "/status":
        return status_reply(state)
    return 404, b"not found\n"
