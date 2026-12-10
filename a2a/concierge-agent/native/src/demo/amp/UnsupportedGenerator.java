package demo.amp;

import io.ballerina.runtime.api.Environment;
import io.ballerina.runtime.api.creators.ErrorCreator;
import io.ballerina.runtime.api.utils.StringUtils;
import io.ballerina.runtime.api.values.BObject;
import io.ballerina.runtime.api.values.BTypedesc;

/**
 * Backs AmpModelProvider.generate(). ai:ModelProvider requires a dependently typed generate(),
 * which Ballerina only allows as an external function. ai:Agent never calls it (it uses chat()),
 * so this just returns an error.
 */
public final class UnsupportedGenerator {
    private UnsupportedGenerator() {
    }

    public static Object generate(Environment env, BObject self, BObject prompt, BTypedesc td) {
        return ErrorCreator.createError(StringUtils.fromString(
                "generate() is not supported by AmpModelProvider; use ai:Agent (chat) instead"));
    }
}
