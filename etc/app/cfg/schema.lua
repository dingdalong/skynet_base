local Schema = {}

function Schema.env(loader)
    return {
        application = loader.application_env(),
        cluster = loader.app_cluster_env(),
    }
end

function Schema.normalize(config)
    require("config.loader").normalize_application(config)
end

function Schema.validate(config, loader)
    loader.validate_application(config)
end

return Schema
