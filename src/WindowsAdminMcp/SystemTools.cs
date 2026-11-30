using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using ModelContextProtocol.Server;

[McpServerToolType]
public sealed class SystemTools
{
    [McpServerTool(Name="windows.system_query",UseStructuredContent=true),
     Description("Read-only native processes/services/network/events/registry/tasks. Exact or paged; no PowerShell.")]
    public static Task<SystemQueryResult> Query(SystemQueryKind kind,[Range(1,int.MaxValue)] int? pid=null,
        [StringLength(256,MinimumLength=1)] string? service_name=null,
        [Range(1,50)] int page_size=50,[Range(0,100000)] int offset=0,
        [Description("Required for EVENT_LOG.")] SystemEventLogKind? event_log=null,[Range(0,65535)] int? event_id=null,
        [Description("Required for REGISTRY.")] SystemRegistryHive? registry_hive=null,
        [Description("Required for REGISTRY, relative to registry_hive.")] [StringLength(512,MinimumLength=1)] string? registry_path=null,
        SystemRegistryView registry_view=SystemRegistryView.DEFAULT,bool include_value=false,
        [StringLength(256,MinimumLength=1)] string? task_folder=null,SystemEventProviderFilter? event_provider=null,
        [Description("Opaque EVENT_LOG continuation returned in next_cursor. Use offset=0 with a cursor; numeric offsets remain supported.")]
        [StringLength(8192,MinimumLength=1)] string? cursor=null,
        CancellationToken cancellationToken=default) =>
        Task.FromResult(SystemSnapshot.Observe(kind,pid,service_name,page_size,offset,cancellationToken,
            event_log,event_id,registry_hive,registry_path,registry_view,include_value,task_folder,event_provider,cursor));
}
