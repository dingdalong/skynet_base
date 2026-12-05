return {
    shutdown_mode = os.getenv("SHUTDOWN_TEST_MODE") or "normal",
    shutdown_port = tonumber(os.getenv("SHUTDOWN_TEST_CONTROL_PORT")) or 18002,
    shutdown_control_dir = os.getenv("SHUTDOWN_TEST_CONTROL_DIR") or "/tmp",
}
