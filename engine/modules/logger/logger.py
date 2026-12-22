from commons.logs import get_logger

logger = get_logger("logger")

LEVELS = {"debug", "info", "warning", "error"}


class Logger:
    """Writes workflow messages to logs/logger.log."""

    def __init__(self, context, **module_config):
        self.context = context
        self.config = module_config or {}

    def run(self, message, level="info"):
        level = str(level).lower()
        if level not in LEVELS:
            return {"status": "fail", "message": f"Unknown log level: {level}", "data": {}}
        getattr(logger, level)(f"[LOGGER] {message}")
        return {"status": "ok", "message": "Message logged", "data": {"message": message, "level": level}}
