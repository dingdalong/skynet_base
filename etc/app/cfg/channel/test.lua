return {
    runtime = { control_port = tonumber(os.getenv("APP_CONTROL_PORT") or "18005") },
    application = { instances = 1 },
}
