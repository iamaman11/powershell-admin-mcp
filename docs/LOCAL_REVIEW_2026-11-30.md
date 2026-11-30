# Local Windows tool review, 2026-11-30

The installed service and operator package identified main commit `b2c7b243561c5c1255346ea6db19d70e7bd1220f` on Windows build 26200. A new elevated USER stdio frontend reached all 24 published methods. The client's existing connection separately returned `Transport closed` on status. These measurements cover the local path. Each row describes the specific operations exercised.

| Published methods | Installed-package observation |
| --- | --- |
| powershell_status, powershell_exec, powershell_job | Legacy and modern clients reached the same service. USER and SYSTEM commands completed with their expected identities. Two USER jobs overlapped a short SYSTEM command. Independent clients recovered the durable result after a frontend exited. |
| powershell_screenshot | A 16 × 16 capture returned PNG bytes with the expected signature and dimensions. |
| powershell_update | STATUS completed. Install, accept and rollback were outside this live test. |
| windows.system_query, windows.tcp_connections | All seven system query kinds and the dedicated TCP query completed. EVENT_LOG required an explicit event_log. |
| windows.network_probe, windows.process_wait_chain | DNS for localhost, loopback TCP connect, HTTP HEAD and HTTP GET completed. The wait-chain query completed for the test client process. |
| windows.file_manage, windows.file_write, windows.file_query, windows.file_read_chunk, windows.file_acl | Created an isolated directory, wrote binary bytes atomically, read the write receipt, queried metadata and ACL, and compared the chunk with direct disk reads. COPY, MOVE and DELETE completed. The moved contents and final absence were checked independently. |
| windows.admin_action | Disabled and enabled a unique temporary scheduled task. Task Scheduler readback showed Disabled and Ready respectively. The fixture removed the task. Service mutations were outside this test. |
| windows.list_windows, windows.inspect_window, windows.capture_window, windows.manage_window | Enumerated and inspected a dedicated WinForms window, captured it and resized it. The installed frontend rejected include_details=true when max_elements was omitted. |
| windows.invoke_element, windows.invoke_locator | Set an edit control twice, once by inspected reference and once by locator. The test form's change handler independently recorded both expected strings. |
| windows.chrome_connection, windows.chrome_tab, windows.chrome_cdp | Listed connections and confirmed consented status. Described the Browser CDP domain. Opened an isolated background tab on a temporary loopback HTTP server, navigated, went back and forward, reloaded and closed the tab. |

## Changed frontend and operator

The local candidate was built with the pinned SDK 10.0.404 after locked restore. The published executable passed the MCP wire regressions for missing event log and registry parameters, detailed inspection with an omitted page size, and rejection of an explicit oversized page. Detailed inspection also completed on the live test form.

The source operator's `check-client` action opened a fresh connection and read an existing job by its operation key. An unknown key returned NOT_FOUND. The installed-candidate smoke test checked the whole published catalog through three clients, recovered the fixture job, and validated the screenshot.

The separately built frontend used the installed service for the live checks. Its update STATUS reported OPERATOR_UNAVAILABLE. Chrome STATUS reported WORKER_FAILED and browser discovery reported CDP_UNAVAILABLE. A tab-open request reported EFFECT_UNKNOWN. An independent installed-client listing subsequently found zero matching fixture URLs. The installed frontend then completed a distinct browser lifecycle test. A packaged candidate upgrade, remote reconnect, TLS probe, service mutations and exhaustive per-action acceptance remain unverified.
