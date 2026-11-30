using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using ModelContextProtocol.Server;

// The SDK derives primitive ranges from DataAnnotations. Cross-parameter
// requirements are expressed here using ordinary JSON Schema conditionals;
// dispatch still enforces the same rules independently of a client's validator.
internal static class AdminToolRegistration
{
    internal static McpServerTool[] Create()
    {
        var methods=typeof(AdminTools).GetMethods(BindingFlags.Public|BindingFlags.Static)
            .Where(m=>m.IsDefined(typeof(McpServerToolAttribute),false)).ToArray();
        return methods.Select(method=>
        {
            var tool=McpServerTool.Create(method);
            if(method.Name==nameof(AdminTools.Job))
                tool.ProtocolTool.InputSchema=JobInputSchema(tool.ProtocolTool.InputSchema);
            return tool;
        }).ToArray();
    }

    internal static JsonElement JobInputSchema(JsonElement generated)
    {
        var schema=JsonNode.Parse(generated.GetRawText())?.AsObject()
            ??throw new InvalidOperationException("Missing powershell_job schema");
        static JsonNode Rule(string json)=>JsonNode.Parse(json)!;
        schema["allOf"]=new JsonArray
        {
            Rule("""{"if":{"properties":{"action":{"const":"submit"}},"required":["action"]},"then":{"required":["operation_key"],"oneOf":[{"required":["command"],"not":{"required":["steps"]}},{"required":["steps"],"not":{"required":["command"]}}],"not":{"required":["job_id"]}}}"""),
            Rule("""{"if":{"properties":{"action":{"enum":["status","logs","cancel","resume","reconcile"]}},"required":["action"]},"then":{"oneOf":[{"required":["job_id"],"not":{"required":["operation_key"]}},{"required":["operation_key"],"not":{"required":["job_id"]}}]}}"""),
            Rule("""{"if":{"properties":{"action":{"enum":["list","prune"]}},"required":["action"]},"then":{"not":{"anyOf":[{"required":["job_id"]},{"required":["operation_key"]}]}}}"""),
            Rule("""{"if":{"properties":{"action":{"const":"resume"}},"required":["action"]},"then":{"required":["expected_completed_steps"]}}"""),
            Rule("""{"if":{"properties":{"action":{"const":"reconcile"}},"required":["action"]},"then":{"required":["decision","evidence"]}}"""),
            Rule("""{"if":{"properties":{"action":{"enum":["submit","status","cancel","resume","reconcile","list","prune"]}},"required":["action"]},"then":{"not":{"anyOf":[{"required":["stdout_offset"]},{"required":["stderr_offset"]},{"required":["output_page_chars"]},{"required":["step_index"]}]}}}""")
        };
        return JsonSerializer.SerializeToElement(schema);
    }
}
