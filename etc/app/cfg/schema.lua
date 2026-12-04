local Schema = {}

function Schema.normalize(config, common)
    require("config.loader").normalize_application(config, common)
end

function Schema.validate(config, loader)
    loader.validate_application(config)
end

return Schema
