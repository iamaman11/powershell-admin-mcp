using System.ComponentModel;
using System.Diagnostics;
using System.Diagnostics.Eventing.Reader;
using System.Net.NetworkInformation;
using System.Security;
using System.Runtime.InteropServices;
using System.ServiceProcess;

// OS-backed read-only queries intentionally run under the authenticated MCP
// frontend's Windows token. They never impersonate SYSTEM, launch PowerShell,
// create a secondary service or treat an inaccessible field as a valid zero.
internal static class SystemSnapshot
{
    internal static bool Valid(SystemQueryKind kind,int? pid,string? serviceName,int pageSize,int offset,
        SystemEventLogKind? eventLog=null,int? eventId=null,SystemRegistryHive? registryHive=null,
        string? registryPath=null,SystemRegistryView registryView=SystemRegistryView.DEFAULT,
        bool includeValue=false,string? taskFolder=null,SystemEventProviderFilter? eventProvider=null,
        string? cursor=null) =>
        Enum.IsDefined(kind) && pageSize is >=1 and <=50 && offset is >=0 and <=100000 &&
        (cursor is null || (kind==SystemQueryKind.EVENT_LOG && offset==0 && cursor.Length is >=1 and <=8192)) &&
        (kind switch
        {
            SystemQueryKind.PROCESSES => NoExtra(eventLog,eventId,registryHive,registryPath,registryView,
                includeValue,taskFolder,eventProvider) && (pid is null or >0) && serviceName is null &&
                (pid is null || offset==0),
            SystemQueryKind.SERVICES => NoExtra(eventLog,eventId,registryHive,registryPath,registryView,
                includeValue,taskFolder,eventProvider) && pid is null && (serviceName is null ||
                (serviceName.Length is >=1 and <=256 && !string.IsNullOrWhiteSpace(serviceName))) &&
                (serviceName is null || offset==0),
            SystemQueryKind.NETWORK_INTERFACES => NoExtra(eventLog,eventId,registryHive,registryPath,registryView,
                includeValue,taskFolder,eventProvider) && pid is null && serviceName is null,
            SystemQueryKind.TCP_CONNECTIONS => NoExtra(eventLog,eventId,registryHive,registryPath,registryView,
                includeValue,taskFolder,eventProvider) && (pid is null or >0) && serviceName is null,
            SystemQueryKind.EVENT_LOG => pid is null && serviceName is null && eventLog is not null &&
                Enum.IsDefined(eventLog.Value) && (eventId is null or >=0 and <=65535) &&
                registryHive is null && registryPath is null && registryView==SystemRegistryView.DEFAULT &&
                !includeValue && taskFolder is null &&
                (eventProvider is null || Enum.IsDefined(eventProvider.Value)),
            SystemQueryKind.REGISTRY => pid is null && serviceName is null && eventLog is null &&
                eventId is null && registryHive is not null && Enum.IsDefined(registryHive.Value) &&
                registryPath is { Length: >=1 and <=512 } && !registryPath.Contains('\0') &&
                Enum.IsDefined(registryView) && taskFolder is null && eventProvider is null,
            SystemQueryKind.SCHEDULED_TASKS => pid is null && serviceName is null && eventLog is null &&
                eventId is null && registryHive is null && registryPath is null &&
                registryView==SystemRegistryView.DEFAULT && !includeValue &&
                eventProvider is null && (taskFolder is null || SystemExtraQueries.ValidTaskFolder(taskFolder)),
            _ => false
        });

    // Validity for existing query variants must not accidentally depend on
    // optional parameters belonging to a different subject domain.
    // Kept in a separate helper to make the old variants' gate legible.
    private static bool NoExtra(SystemEventLogKind? eventLog,int? eventId,
        SystemRegistryHive? hive,string? path,SystemRegistryView view,bool includeValue,string? taskFolder,
        SystemEventProviderFilter? eventProvider) =>
        eventLog is null && eventId is null && hive is null && path is null &&
        view==SystemRegistryView.DEFAULT && !includeValue && taskFolder is null && eventProvider is null;

    // Called only after Valid has rejected the request. Never echo parameter
    // values: registry paths and service names can contain private information.
    private static ArgumentDiagnostic InvalidArgument(SystemQueryKind kind,int? pid,string? serviceName,
        int pageSize,int offset,SystemEventLogKind? eventLog,int? eventId,
        SystemRegistryHive? registryHive,string? registryPath,SystemRegistryView registryView,
        bool includeValue,string? taskFolder,SystemEventProviderFilter? eventProvider,string? cursor)
    {
        if(!Enum.IsDefined(kind))return new("kind","UNSUPPORTED_VALUE");
        if(pageSize is <1 or >50)return new("page_size","OUT_OF_RANGE","1..50");
        if(offset is <0 or >100000)return new("offset","OUT_OF_RANGE","0..100000");
        if(cursor is not null && (kind!=SystemQueryKind.EVENT_LOG || offset!=0 || cursor.Length is <1 or >8192))
            return new("cursor","REQUIRES_EVENT_LOG_AND_ZERO_OFFSET");
        if(pid is <=0)return new("pid","OUT_OF_RANGE","1..2147483647");
        if(serviceName is not null && (serviceName.Length is <1 or >256 || string.IsNullOrWhiteSpace(serviceName)))
            return new("service_name","INVALID_NAME");
        if(kind==SystemQueryKind.EVENT_LOG && eventLog is null)
            return new("event_log","REQUIRED_FOR_EVENT_LOG",string.Join(", ",Enum.GetNames<SystemEventLogKind>()));
        if(kind==SystemQueryKind.REGISTRY && registryHive is null)
            return new("registry_hive","REQUIRED_FOR_REGISTRY",string.Join(", ",Enum.GetNames<SystemRegistryHive>()));
        if(kind==SystemQueryKind.REGISTRY && string.IsNullOrEmpty(registryPath))
            return new("registry_path","REQUIRED_FOR_REGISTRY");
        if(kind==SystemQueryKind.REGISTRY &&
            (registryPath!.Length>512 || registryPath.Contains('\0')))
            return new("registry_path","INVALID_PATH");
        if(kind==SystemQueryKind.SCHEDULED_TASKS && taskFolder is not null &&
            !SystemExtraQueries.ValidTaskFolder(taskFolder))return new("task_folder","INVALID_PATH");
        if(kind==SystemQueryKind.PROCESSES && pid is not null && offset!=0)
            return new("offset","FILTERED_QUERY_REQUIRES_ZERO_OFFSET");
        if(kind==SystemQueryKind.SERVICES && serviceName is not null && offset!=0)
            return new("offset","FILTERED_QUERY_REQUIRES_ZERO_OFFSET");
        if(pid is not null && kind is not (SystemQueryKind.PROCESSES or SystemQueryKind.TCP_CONNECTIONS))
            return new("pid","NOT_APPLICABLE_TO_KIND");
        if(serviceName is not null && kind!=SystemQueryKind.SERVICES)
            return new("service_name","NOT_APPLICABLE_TO_KIND");
        if(eventLog is not null && (kind!=SystemQueryKind.EVENT_LOG || !Enum.IsDefined(eventLog.Value)))
            return new("event_log","NOT_APPLICABLE_OR_INVALID");
        if(eventId is not null && (kind!=SystemQueryKind.EVENT_LOG || eventId is <0 or >65535))
            return new("event_id","NOT_APPLICABLE_OR_INVALID");
        if(eventProvider is not null && (kind!=SystemQueryKind.EVENT_LOG || !Enum.IsDefined(eventProvider.Value)))
            return new("event_provider","NOT_APPLICABLE_OR_INVALID");
        if(registryHive is not null && (kind!=SystemQueryKind.REGISTRY || !Enum.IsDefined(registryHive.Value)))
            return new("registry_hive","NOT_APPLICABLE_OR_INVALID");
        if(registryPath is not null && kind!=SystemQueryKind.REGISTRY)
            return new("registry_path","NOT_APPLICABLE_TO_KIND");
        if(registryView!=SystemRegistryView.DEFAULT && kind!=SystemQueryKind.REGISTRY ||
            kind==SystemQueryKind.REGISTRY && !Enum.IsDefined(registryView))
            return new("registry_view","NOT_APPLICABLE_OR_INVALID");
        if(includeValue && kind!=SystemQueryKind.REGISTRY)
            return new("include_value","NOT_APPLICABLE_TO_KIND");
        if(taskFolder is not null && kind!=SystemQueryKind.SCHEDULED_TASKS)
            return new("task_folder","NOT_APPLICABLE_TO_KIND");
        return new("query","INVALID_PARAMETER_COMBINATION");
    }

    internal static SystemQueryResult Observe(SystemQueryKind kind,int? pid,string? serviceName,
        int pageSize,int offset,CancellationToken ct,SystemEventLogKind? eventLog=null,int? eventId=null,
        SystemRegistryHive? registryHive=null,string? registryPath=null,
        SystemRegistryView registryView=SystemRegistryView.DEFAULT,bool includeValue=false,
        string? taskFolder=null,SystemEventProviderFilter? eventProvider=null,string? cursor=null)
    {
        var watch=Stopwatch.StartNew();
        var at=DateTimeOffset.UtcNow;
        SystemQueryResult Result(SystemQueryCode code,int? nativeError=null) =>
            new(code,kind,at,NativeError:nativeError,ElapsedMs:watch.ElapsedMilliseconds);
        if(!Valid(kind,pid,serviceName,pageSize,offset,eventLog,eventId,registryHive,registryPath,
            registryView,includeValue,taskFolder,eventProvider,cursor))
        {
            ArgumentDiagnostic issue=InvalidArgument(kind,pid,serviceName,pageSize,offset,
                eventLog,eventId,registryHive,registryPath,registryView,includeValue,
                taskFolder,eventProvider,cursor);
            return Result(SystemQueryCode.INVALID_ARGUMENT) with { ArgumentError = issue };
        }
        if(!OperatingSystem.IsWindows())return Result(SystemQueryCode.UNSUPPORTED_PLATFORM);
        ct.ThrowIfCancellationRequested();
        try
        {
            switch(kind)
            {
                case SystemQueryKind.PROCESSES:
                {
                    // Page PID/name first; potentially protected details are read
                    // only for the explicit PID to avoid slow global module scans.
                    var processes=Process.GetProcesses();
                    try
                    {
                        var ancestry=SystemProcessQueries.Read(ct);
                        var ordered=processes.OrderBy(p=>p.Id).ToArray();
                        if(pid is not null)ordered=ordered.Where(p=>p.Id==pid).ToArray();
                        if(ordered.Length==0)return Result(SystemQueryCode.NOT_FOUND);
                        var page=ordered.Skip(offset).Take(pageSize).ToArray();
                        var entries=new List<SystemProcessInfo>(page.Length);
                        foreach(var process in page)
                        {
                            ct.ThrowIfCancellationRequested();
                            string name="";
                            int? session=null;
                            long? memory=null;
                            int? handles=null;
                            DateTimeOffset? start=null;
                            string? path=null;
                            long? cpu=null;
                            bool partial=false;
                            try { name=process.ProcessName; } catch(Exception e) when(e is Win32Exception or InvalidOperationException) { partial=true; }
                            try { session=process.SessionId; } catch(Exception e) when(e is Win32Exception or InvalidOperationException) { partial=true; }
                            try { memory=process.WorkingSet64; } catch(Exception e) when(e is Win32Exception or InvalidOperationException) { partial=true; }
                            try { handles=process.HandleCount; } catch(Exception e) when(e is Win32Exception or InvalidOperationException) { partial=true; }
                            if(pid is not null)
                            {
                                try { start=process.StartTime.ToUniversalTime(); } catch(Exception e) when(e is Win32Exception or InvalidOperationException) { partial=true; }
                                try { path=process.MainModule?.FileName; } catch(Exception e) when(e is Win32Exception or InvalidOperationException) { partial=true; }
                                try { cpu=(long)process.TotalProcessorTime.TotalMilliseconds; } catch(Exception e) when(e is Win32Exception or InvalidOperationException) { partial=true; }
                            }
                            var lineage=ancestry is not null && ancestry.TryGetValue(process.Id,out var observed)
                                ? observed : null;
                            entries.Add(new(process.Id,name,session,memory,handles,start,path,cpu,
                                partial || lineage is null, lineage?.ParentPid,lineage?.ThreadCount));
                        }
                        int? next=offset+page.Length<ordered.Length?offset+page.Length:null;
                        return new(SystemQueryCode.COMPLETED,kind,at,Processes:[..entries],
                            NextOffset:next,ElapsedMs:watch.ElapsedMilliseconds);
                    }
                    finally {foreach(var process in processes)process.Dispose();}
                }
                case SystemQueryKind.SERVICES:
                {
                    var services=ServiceController.GetServices();
                    try
                    {
                        var ordered=services.OrderBy(s=>s.ServiceName,StringComparer.OrdinalIgnoreCase).ToArray();
                        if(serviceName is not null)
                            ordered=ordered.Where(s=>s.ServiceName.Equals(serviceName,StringComparison.OrdinalIgnoreCase)).ToArray();
                        if(ordered.Length==0)return Result(SystemQueryCode.NOT_FOUND);
                        var page=ordered.Skip(offset).Take(pageSize).ToArray();
                        var entries=new List<SystemServiceInfo>(page.Length);
                        foreach(var service in page)
                        {
                            ct.ThrowIfCancellationRequested();
                            string status="UNKNOWN",type="UNKNOWN";
                            bool? stop=null,pause=null;
                            SystemServiceStartMode? startMode=null;
                            string[]? dependencies=null;
                            bool truncated=false;
                            bool partial=false;
                            try
                            {
                                status=service.Status.ToString();
                                type=service.ServiceType.ToString();
                                stop=service.CanStop;
                                pause=service.CanPauseAndContinue;
                            }
                            catch(Exception e) when(e is Win32Exception or InvalidOperationException)
                            { partial=true; }
                            if(serviceName is not null)
                            {
                                try
                                {
                                    startMode=service.StartType switch
                                    {
                                        ServiceStartMode.Boot=>SystemServiceStartMode.BOOT,
                                        ServiceStartMode.System=>SystemServiceStartMode.SYSTEM,
                                        ServiceStartMode.Automatic=>SystemServiceStartMode.AUTOMATIC,
                                        ServiceStartMode.Manual=>SystemServiceStartMode.MANUAL,
                                        ServiceStartMode.Disabled=>SystemServiceStartMode.DISABLED,
                                        _=>SystemServiceStartMode.UNKNOWN
                                    };
                                    var dependsOn=service.ServicesDependedOn;
                                    try
                                    {
                                        truncated=dependsOn.Length>64;
                                        dependencies=dependsOn.Take(64).Select(x=>x.ServiceName)
                                            .Order(StringComparer.OrdinalIgnoreCase).ToArray();
                                    }
                                    finally {foreach(var dependency in dependsOn)dependency.Dispose();}
                                }
                                catch(Exception e) when(e is Win32Exception or InvalidOperationException)
                                {partial=true;}
                            }
                            entries.Add(new(service.ServiceName,service.DisplayName,status,type,stop,pause,
                                partial,startMode,dependencies,truncated));
                        }
                        int? next=offset+page.Length<ordered.Length?offset+page.Length:null;
                        return new(SystemQueryCode.COMPLETED,kind,at,Services:[..entries],
                            NextOffset:next,ElapsedMs:watch.ElapsedMilliseconds);
                    }
                    finally {foreach(var service in services)service.Dispose();}
                }
                case SystemQueryKind.NETWORK_INTERFACES:
                {
                    var ordered=NetworkInterface.GetAllNetworkInterfaces()
                        .OrderBy(n=>n.Name,StringComparer.OrdinalIgnoreCase).ToArray();
                    var page=ordered.Skip(offset).Take(pageSize).ToArray();
                    var entries=new List<SystemNetworkInterfaceInfo>(page.Length);
                    foreach(var nic in page)
                    {
                        ct.ThrowIfCancellationRequested();
                        string[] addresses=[],dns=[];
                        bool partial=false;
                        try
                        {
                            var properties=nic.GetIPProperties();
                            addresses=properties.UnicastAddresses.Select(x=>x.Address.ToString()).Take(32).ToArray();
                            dns=properties.DnsAddresses.Select(x=>x.ToString()).Take(16).ToArray();
                        }
                        catch(NetworkInformationException) { partial=true; }
                        entries.Add(new(nic.Id,nic.Name,nic.NetworkInterfaceType.ToString(),
                            nic.OperationalStatus.ToString(),nic.Speed,addresses,dns,partial));
                    }
                    int? next=offset+page.Length<ordered.Length?offset+page.Length:null;
                    return new(SystemQueryCode.COMPLETED,kind,at,NetworkInterfaces:[..entries],
                        NextOffset:next,ElapsedMs:watch.ElapsedMilliseconds);
                }
                case SystemQueryKind.EVENT_LOG:
                    return SystemExtraQueries.Events(kind,at,watch,eventLog!.Value,eventId,
                        eventProvider,pageSize,offset,ct,cursor);
                case SystemQueryKind.REGISTRY:
                    return SystemExtraQueries.Registry(kind,at,watch,registryHive!.Value,registryPath!,
                        registryView,includeValue,pageSize,offset,ct);
                case SystemQueryKind.SCHEDULED_TASKS:
                    return SystemExtraQueries.Tasks(kind,at,watch,taskFolder??"\\",pageSize,offset,ct);
                case SystemQueryKind.TCP_CONNECTIONS:
                    return SystemTcpQueries.Connections(kind,at,watch,pid,pageSize,offset,ct);
                default:return Result(SystemQueryCode.INVALID_ARGUMENT);
            }
        }
        catch(Win32Exception e) {return Result(SystemQueryCode.QUERY_FAILED,e.NativeErrorCode);}
        catch(EventLogException e) {return Result(e.HResult==unchecked((int)0x80070005)?
            SystemQueryCode.ACCESS_DENIED:SystemQueryCode.QUERY_FAILED,e.HResult);}
        catch(COMException e) {return Result(e.HResult==unchecked((int)0x80070005)?
            SystemQueryCode.ACCESS_DENIED:SystemQueryCode.QUERY_FAILED,e.HResult);}
        catch(System.TimeoutException) {return Result(SystemQueryCode.TIMEOUT);}
        catch(UnauthorizedAccessException) {return Result(SystemQueryCode.ACCESS_DENIED);}
        catch(SecurityException) {return Result(SystemQueryCode.ACCESS_DENIED);}
        catch(Exception e) when(e is InvalidOperationException or NetworkInformationException or IOException or ArgumentException)
        {return Result(SystemQueryCode.QUERY_FAILED);}
    }
}
