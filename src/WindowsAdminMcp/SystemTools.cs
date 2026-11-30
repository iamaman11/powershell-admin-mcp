using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using ModelContextProtocol.Server;

[McpServerToolType]
public sealed class SystemTools
{
    [McpServerTool(Name="windows.system_query",UseStructuredContent=true),
     Description("Read-only native processes/services/network/events/registry/tasks. Exact or paged; no PowerShell.")]
    public static Task<SystemQueryResult> Query(SystemQueryKind kind,int? pid=null,
        string? service_name=null,[Range(1,50)] int page_size=50,[Range(0,100000)] int offset=0,
        SystemEventLogKind? event_log=null,int? event_id=null,
        SystemRegistryHive? registry_hive=null,string? registry_path=null,
        SystemRegistryView registry_view=SystemRegistryView.DEFAULT,bool include_value=false,
        string? task_folder=null,SystemEventProviderFilter? event_provider=null,
        [Description("Opaque EVENT_LOG continuation returned in next_cursor. Use offset=0 with a cursor; numeric offsets remain supported.")] string? cursor=null,
        CancellationToken cancellationToken=default) =>
        Task.FromResult(SystemSnapshot.Observe(kind,pid,service_name,page_size,offset,cancellationToken,
            event_log,event_id,registry_hive,registry_path,registry_view,include_value,task_folder,event_provider,cursor));
}
