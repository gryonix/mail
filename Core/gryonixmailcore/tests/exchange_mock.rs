//! Exchange through the whole engine, against stand-in servers: Microsoft
//! Graph (JSON) and Exchange Web Services (SOAP). Nothing here touches a real
//! Microsoft server — that part has to be tried by hand.

use std::sync::{Arc, Mutex};

use gryonixmailcore::{
    suggest_ews_account, suggest_graph_account, MailEngine, MailboxRole, MessageSort, OutgoingMessage,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

type Seen = Arc<Mutex<Vec<String>>>;

/// A server that answers every request through `route(request_text)`.
async fn server(route: impl Fn(&str) -> (u16, &'static str, String) + Send + Sync + 'static) -> (String, Seen) {
    let seen: Seen = Arc::new(Mutex::new(vec![]));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let log = seen.clone();
    let route = Arc::new(route);
    tokio::spawn(async move {
        loop {
            let Ok((mut sock, _)) = listener.accept().await else { return };
            let (log, route) = (log.clone(), route.clone());
            tokio::spawn(async move {
                let mut buf = vec![0u8; 1 << 20];
                let mut got = 0;
                loop {
                    let n = sock.read(&mut buf[got..]).await.unwrap_or(0);
                    if n == 0 {
                        break;
                    }
                    got += n;
                    let text = String::from_utf8_lossy(&buf[..got]).to_string();
                    if let Some(end) = text.find("\r\n\r\n") {
                        let len = text[..end]
                            .lines()
                            .find_map(|l| {
                                l.to_ascii_lowercase()
                                    .strip_prefix("content-length:")
                                    .map(|v| v.trim().parse::<usize>().unwrap_or(0))
                            })
                            .unwrap_or(0);
                        if got >= end + 4 + len {
                            break;
                        }
                    }
                }
                let req = String::from_utf8_lossy(&buf[..got]).to_string();
                log.lock().unwrap().push(req.clone());
                let (status, ctype, body) = route(&req);
                let reply = format!(
                    "HTTP/1.1 {status} X\r\ncontent-type: {ctype}\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = sock.write_all(reply.as_bytes()).await;
            });
        }
    });
    (format!("http://{addr}"), seen)
}

const MIME: &str = "From: Ann <ann@x.org>\r\nTo: me@x.org\r\nSubject: Hi\r\nMessage-ID: <a@x>\r\n\
Content-Type: text/plain; charset=utf-8\r\n\r\nHello from Exchange";

fn b64(s: &str) -> String {
    use base64::Engine as _;
    base64::engine::general_purpose::STANDARD.encode(s)
}

fn engine() -> Arc<MailEngine> {
    MailEngine::new(":memory:".into()).unwrap()
}

fn soap(inner: &str) -> String {
    format!(
        "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" \
xmlns:t=\"http://schemas.microsoft.com/exchange/services/2006/types\" \
xmlns:m=\"http://schemas.microsoft.com/exchange/services/2006/messages\"><s:Body>{inner}</s:Body></s:Envelope>"
    )
}

fn ews_route(req: &str) -> (u16, &'static str, String) {
    let body = req.split("\r\n\r\n").nth(1).unwrap_or("");
    let xml = "text/xml";
    if body.contains("<m:ResolveNames") {
        return (200, xml, soap("<m:ResolveNamesResponse><m:ResponseMessages><m:ResolveNamesResponseMessage ResponseClass=\"Success\">\
<m:ResponseCode>NoError</m:ResponseCode><m:ResolutionSet><t:Resolution><t:Mailbox><t:Name>Mia Muster</t:Name>\
<t:EmailAddress>me@corp.example</t:EmailAddress></t:Mailbox></t:Resolution></m:ResolutionSet>\
</m:ResolveNamesResponseMessage></m:ResponseMessages></m:ResolveNamesResponse>"));
    }
    if body.contains("<m:GetFolder>") {
        let n = body.matches("DistinguishedFolderId").count();
        let ids = ["INBOX", "DRAFTS", "SENT", "TRASH", "JUNK"];
        let msgs: String = (0..n)
            .map(|i| match ids.get(i) {
                Some(id) => format!(
                    "<m:GetFolderResponseMessage ResponseClass=\"Success\"><m:ResponseCode>NoError</m:ResponseCode>\
<m:Folders><t:Folder><t:FolderId Id=\"{id}\"/></t:Folder></m:Folders></m:GetFolderResponseMessage>"
                ),
                None => "<m:GetFolderResponseMessage ResponseClass=\"Error\"><m:ResponseCode>ErrorFolderNotFound</m:ResponseCode></m:GetFolderResponseMessage>".into(),
            })
            .collect();
        return (200, xml, soap(&format!("<m:GetFolderResponse><m:ResponseMessages>{msgs}</m:ResponseMessages></m:GetFolderResponse>")));
    }
    if body.contains("<m:FindFolder") {
        let f = |id: &str, name: &str, class: &str, parent: &str| {
            format!(
                "<t:Folder><t:FolderId Id=\"{id}\"/><t:ParentFolderId Id=\"{parent}\"/><t:FolderClass>{class}</t:FolderClass>\
<t:DisplayName>{name}</t:DisplayName><t:TotalCount>3</t:TotalCount><t:UnreadCount>1</t:UnreadCount></t:Folder>"
            )
        };
        let folders = [
            f("INBOX", "Inbox", "IPF.Note", "ROOT"),
            f("DRAFTS", "Drafts", "IPF.Note", "ROOT"),
            f("SENT", "Sent Items", "IPF.Note", "ROOT"),
            f("TRASH", "Deleted Items", "IPF.Note", "ROOT"),
            f("CAL", "Calendar", "IPF.Appointment", "ROOT"),
            f("PROJ", "Projects", "IPF.Note", "INBOX"),
        ]
        .concat();
        return (200, xml, soap(&format!(
            "<m:FindFolderResponse><m:ResponseMessages><m:FindFolderResponseMessage ResponseClass=\"Success\">\
<m:ResponseCode>NoError</m:ResponseCode><m:RootFolder><t:Folders>{folders}</t:Folders></m:RootFolder>\
</m:FindFolderResponseMessage></m:ResponseMessages></m:FindFolderResponse>")));
    }
    if body.contains("<m:FindItem") {
        return (200, xml, soap(
            "<m:FindItemResponse><m:ResponseMessages><m:FindItemResponseMessage ResponseClass=\"Success\">\
<m:ResponseCode>NoError</m:ResponseCode><m:RootFolder><t:Items><t:Message><t:ItemId Id=\"ITEM1\"/>\
<t:Subject>Hi</t:Subject><t:DateTimeReceived>2026-12-12T10:00:00Z</t:DateTimeReceived><t:Size>900</t:Size>\
<t:HasAttachments>false</t:HasAttachments><t:From><t:Mailbox><t:Name>Ann</t:Name><t:EmailAddress>ann@x.org</t:EmailAddress></t:Mailbox></t:From>\
<t:ToRecipients><t:Mailbox><t:EmailAddress>me@x.org</t:EmailAddress></t:Mailbox></t:ToRecipients>\
<t:InternetMessageId>&lt;a@x&gt;</t:InternetMessageId><t:IsRead>false</t:IsRead></t:Message></t:Items></m:RootFolder>\
</m:FindItemResponseMessage></m:ResponseMessages></m:FindItemResponse>"));
    }
    if body.contains("<m:GetItem") {
        return (200, xml, soap(&format!(
            "<m:GetItemResponse><m:ResponseMessages><m:GetItemResponseMessage ResponseClass=\"Success\">\
<m:ResponseCode>NoError</m:ResponseCode><m:Items><t:Message><t:MimeContent CharacterSet=\"UTF-8\">{}</t:MimeContent></t:Message></m:Items>\
</m:GetItemResponseMessage></m:ResponseMessages></m:GetItemResponse>", b64(MIME))));
    }
    let name = ["UpdateItem", "MoveItem", "DeleteItem", "CreateItem"]
        .into_iter()
        .find(|n| body.contains(&format!("<m:{n}")))
        .unwrap_or("Unknown");
    (200, xml, soap(&format!(
        "<m:{name}Response><m:ResponseMessages><m:{name}ResponseMessage ResponseClass=\"Success\">\
<m:ResponseCode>NoError</m:ResponseCode></m:{name}ResponseMessage></m:ResponseMessages></m:{name}Response>")))
}

#[tokio::test]
async fn an_ews_account_syncs_reads_flags_moves_and_sends() {
    let (url, seen) = server(ews_route).await;
    let e = engine();
    let cfg = suggest_ews_account("me@corp.example".into(), "ews1".into(), format!("{url}/EWS/Exchange.asmx"));
    e.add_account(cfg, "secret".into()).await.unwrap();
    // The owner's name comes from the directory, not from the sheet.
    let saved = e.accounts().unwrap();
    assert_eq!(saved.iter().find(|a| a.id == "ews1").unwrap().display_name, "Mia Muster");

    let boxes = e.sync_mailboxes("ews1".into()).await.unwrap();
    let names: Vec<_> = boxes.iter().map(|b| b.name.as_str()).collect();
    assert!(names.contains(&"Inbox") && names.contains(&"Inbox/Projects"), "{names:?}");
    assert!(!names.contains(&"Calendar"), "only mail folders belong in the list");
    assert!(boxes.iter().any(|b| b.role == MailboxRole::Sent && b.name == "Sent Items"));
    assert!(boxes.iter().any(|b| b.role == MailboxRole::Trash));

    e.sync_messages("ews1".into(), "Inbox".into(), 50).await.unwrap();
    let rows = e.cached_messages("ews1".into(), "Inbox".into(), 10, 0, MessageSort::DateNewest).unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].subject, "Hi");
    assert_eq!(rows[0].from_addr, "ann@x.org");
    assert!(!rows[0].seen);
    let uid = rows[0].uid;

    // The second sync does not duplicate the row.
    e.sync_messages("ews1".into(), "Inbox".into(), 50).await.unwrap();
    assert_eq!(e.cached_message_count("ews1".into(), "Inbox".into()).unwrap(), 1);

    let body = e.message_body("ews1".into(), "Inbox".into(), uid).await.unwrap();
    assert!(body.text.unwrap_or_default().contains("Hello from Exchange"));

    e.set_seen("ews1".into(), "Inbox".into(), uid, true).await.unwrap();
    e.delete_message("ews1".into(), "Inbox".into(), uid).await.unwrap();
    assert_eq!(e.cached_message_count("ews1".into(), "Inbox".into()).unwrap(), 0);

    e.send(
        "ews1".into(),
        OutgoingMessage {
            to: vec!["bob@x.org".into()],
            cc: vec![],
            bcc: vec!["hidden@x.org".into()],
            subject: "Re".into(),
            body_text: "ok".into(),
            attachments: vec![],
            in_reply_to: String::new(),
            references: String::new(),
            quote_plain: String::new(),
            quoted_html: String::new(),
            link_cards_html: String::new(),
            from: "shop@x.org".into(), from_once: true, from_name: "Shop".into(), message_id: String::new(),
            sign: false,
            encrypt: false,
            sealed: None,
        },
    )
    .await
    .unwrap();

    let log = seen.lock().unwrap().join("\n=====\n");
    assert!(log.contains("authorization: Basic") || log.contains("Authorization: Basic"));
    assert!(log.contains("message:IsRead") && log.contains("<t:IsRead>true</t:IsRead>"));
    assert!(log.contains("MoveItem"), "delete goes to Deleted Items first");
    assert!(log.contains("SendAndSaveCopy"));
    // The Bcc recipient travels inside the MIME that was sent.
    let send_req = seen.lock().unwrap().iter().find(|r| r.contains("SendAndSaveCopy")).cloned().unwrap();
    let mime_b64 = send_req.split("CharacterSet=\"UTF-8\">").nth(1).unwrap().split('<').next().unwrap().to_string();
    use base64::Engine as _;
    let mime = String::from_utf8(base64::engine::general_purpose::STANDARD.decode(mime_b64).unwrap()).unwrap();
    assert!(mime.starts_with("Bcc: hidden@x.org"), "{mime}");
    assert!(mime.contains("bob@x.org"));
    assert!(mime.contains("From: \"Shop\" <shop@x.org>"), "{mime}");
}

#[tokio::test]
async fn an_ews_server_wanting_ntlm_is_named_not_blamed_on_the_password() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else { return };
            tokio::spawn(async move {
                let mut b = vec![0u8; 8192];
                let _ = s.read(&mut b).await;
                let _ = s
                    .write_all(b"HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: NTLM\r\nWWW-Authenticate: Negotiate\r\ncontent-length: 0\r\nconnection: close\r\n\r\n")
                    .await;
            });
        }
    });
    let cfg = suggest_ews_account("me@corp.example".into(), "x".into(), format!("http://{addr}/EWS/Exchange.asmx"));
    let err = engine().add_account(cfg, "pw".into()).await.unwrap_err().to_string();
    assert!(err.contains("NTLM"), "{err}");
}

/// A server that redirects EWS to a web sign-in page (forms login, SSO, a proxy):
/// the error must name the address, the redirect and the page's title.
#[tokio::test]
async fn a_web_page_in_place_of_ews_is_described_in_the_error() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else { return };
            tokio::spawn(async move {
                let mut b = vec![0u8; 8192];
                let n = s.read(&mut b).await.unwrap_or(0);
                let req = String::from_utf8_lossy(&b[..n]).to_string();
                let reply = if req.starts_with("POST /EWS/") || req.starts_with("GET /EWS/") {
                    "HTTP/1.1 302 Found\r\nLocation: /login/index.html\r\ncontent-length: 0\r\nconnection: close\r\n\r\n".to_string()
                } else {
                    let page = "<html><head><title>  Sign in to  your account </title></head><body>Login</body></html>";
                    format!("HTTP/1.1 200 OK\r\ncontent-type: text/html\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{page}", page.len())
                };
                let _ = s.write_all(reply.as_bytes()).await;
            });
        }
    });
    let cfg = suggest_ews_account("me@corp.example".into(), "x".into(), format!("http://{addr}/EWS/Exchange.asmx"));
    let err = engine().add_account(cfg, "pw".into()).await.unwrap_err().to_string();
    assert!(err.contains("HTTP 200"), "{err}");
    assert!(err.contains("redirect to"), "{err}");
    assert!(err.contains("/login/index.html"), "{err}");
    assert!(err.contains("Sign in to your account"), "{err}");
}

fn graph_route(req: &str) -> (u16, &'static str, String) {
    let line = req.lines().next().unwrap_or("");
    let json = "application/json";
    if line.starts_with("GET /me?") {
        return (200, json, "{\"displayName\":\"Gina Graph\"}".into());
    }
    if line.starts_with("GET /me/mailFolders/inbox") {
        return (200, json, r#"{"id":"F-INBOX"}"#.into());
    }
    if line.starts_with("GET /me/mailFolders/drafts") {
        return (200, json, r#"{"id":"F-DRAFTS"}"#.into());
    }
    if line.starts_with("GET /me/mailFolders/sentitems") {
        return (200, json, r#"{"id":"F-SENT"}"#.into());
    }
    if line.starts_with("GET /me/mailFolders/deleteditems") {
        return (200, json, r#"{"id":"F-TRASH"}"#.into());
    }
    if line.starts_with("GET /me/mailFolders/junkemail") || line.starts_with("GET /me/mailFolders/archive") {
        return (404, json, r#"{"error":{"message":"not found"}}"#.into());
    }
    if line.contains("/childFolders") {
        return (200, json, r#"{"value":[{"id":"F-SUB","displayName":"Projects","totalItemCount":1,"unreadItemCount":0,"childFolderCount":0}]}"#.into());
    }
    if line.starts_with("GET /me/mailFolders?") {
        return (200, json, r#"{"value":[
{"id":"F-INBOX","displayName":"Inbox","totalItemCount":2,"unreadItemCount":1,"childFolderCount":1},
{"id":"F-DRAFTS","displayName":"Drafts","totalItemCount":0,"unreadItemCount":0,"childFolderCount":0},
{"id":"F-SENT","displayName":"Sent Items","totalItemCount":0,"unreadItemCount":0,"childFolderCount":0},
{"id":"F-TRASH","displayName":"Deleted Items","totalItemCount":0,"unreadItemCount":0,"childFolderCount":0}]}"#.into());
    }
    if line.starts_with("GET /me/mailFolders/F-INBOX/messages") {
        return (200, json, r#"{"value":[{"id":"M1=","subject":"Hi","from":{"emailAddress":{"name":"Ann","address":"ann@x.org"}},
"toRecipients":[{"emailAddress":{"address":"me@x.org"}}],"ccRecipients":[],"internetMessageId":"<a@x>",
"receivedDateTime":"2026-12-12T10:00:00Z","isRead":false,"flag":{"flagStatus":"notFlagged"},"hasAttachments":false,"bodyPreview":"Hello"}]}"#.into());
    }
    if line.contains("/$value") {
        return (200, "message/rfc822", MIME.to_string());
    }
    if line.starts_with("POST /me/sendMail") {
        return (202, json, String::new());
    }
    if line.starts_with("POST /me/messages/") && line.contains("/move") {
        return (201, json, r#"{"id":"M1-MOVED"}"#.into());
    }
    (200, json, "{}".into())
}

#[tokio::test]
async fn a_graph_account_syncs_reads_flags_moves_and_sends() {
    let (url, seen) = server(graph_route).await;
    let e = engine();
    let mut cfg = suggest_graph_account("me@contoso.example".into(), "g1".into());
    cfg.jmap_url = url; // a stand-in Graph
    let secret = format!("\u{1}xoauth2\u{1}{}", "tok123");
    e.add_account(cfg, secret).await.unwrap();
    assert_eq!(e.accounts().unwrap().iter().find(|a| a.id == "g1").unwrap().display_name, "Gina Graph");

    let boxes = e.sync_mailboxes("g1".into()).await.unwrap();
    let names: Vec<_> = boxes.iter().map(|b| b.name.as_str()).collect();
    assert!(names.contains(&"Inbox") && names.contains(&"Inbox/Projects"), "{names:?}");
    assert!(boxes.iter().any(|b| b.role == MailboxRole::Inbox && b.name == "Inbox"));
    assert!(boxes.iter().any(|b| b.role == MailboxRole::Trash));

    e.sync_messages("g1".into(), "Inbox".into(), 50).await.unwrap();
    let rows = e.cached_messages("g1".into(), "Inbox".into(), 10, 0, MessageSort::DateNewest).unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].from_addr, "ann@x.org");
    let uid = rows[0].uid;

    let body = e.message_body("g1".into(), "Inbox".into(), uid).await.unwrap();
    assert!(body.text.unwrap_or_default().contains("Hello from Exchange"));

    e.set_seen("g1".into(), "Inbox".into(), uid, true).await.unwrap();
    e.set_flagged("g1".into(), "Inbox".into(), uid, true).await.unwrap();
    e.delete_message("g1".into(), "Inbox".into(), uid).await.unwrap();

    e.send(
        "g1".into(),
        OutgoingMessage {
            to: vec!["bob@x.org".into()],
            cc: vec![],
            bcc: vec![],
            subject: "Re".into(),
            body_text: "ok".into(),
            attachments: vec![],
            in_reply_to: String::new(),
            references: String::new(),
            quote_plain: String::new(),
            quoted_html: String::new(),
            link_cards_html: String::new(),
            from: "shop@x.org".into(), from_once: true, from_name: "Shop".into(), message_id: String::new(),
            sign: false,
            encrypt: false,
            sealed: None,
        },
    )
    .await
    .unwrap();

    let log = seen.lock().unwrap().join("\n=====\n");
    assert!(log.contains("authorization: Bearer tok123") || log.contains("Authorization: Bearer tok123"));
    assert!(log.contains("PATCH /me/messages/M1%3D") && log.contains("\"isRead\":true"));
    assert!(log.contains("\"flagStatus\":\"flagged\""));
    assert!(log.contains("\"destinationId\":\"F-TRASH\""));
    assert!(log.contains("POST /me/sendMail"));
    let send_req = seen.lock().unwrap().iter().find(|r| r.contains("POST /me/sendMail")).cloned().unwrap();
    use base64::Engine as _;
    let mime = String::from_utf8(base64::engine::general_purpose::STANDARD.decode(send_req.trim_end().lines().last().unwrap()).unwrap()).unwrap();
    assert!(mime.contains("From: \"Shop\" <shop@x.org>"), "{mime}");
}

#[tokio::test]
async fn graph_refuses_a_password_and_says_to_sign_in() {
    let cfg = suggest_graph_account("me@contoso.example".into(), "g2".into());
    let err = engine().add_account(cfg, "just-a-password".into()).await.unwrap_err().to_string();
    assert!(err.contains("Microsoft sign-in"), "{err}");
}

// MARK: - Creating a folder

#[tokio::test]
async fn an_ews_folder_can_be_created_and_then_shows_up() {
    use std::sync::atomic::{AtomicBool, Ordering};
    let made = Arc::new(AtomicBool::new(false));
    let flag = made.clone();
    let (url, seen) = server(move |req| {
        let body = req.split("\r\n\r\n").nth(1).unwrap_or("");
        if body.contains("<m:CreateFolder>") {
            flag.store(true, Ordering::SeqCst);
            return (200, "text/xml", soap(
                "<m:CreateFolderResponse><m:ResponseMessages><m:CreateFolderResponseMessage ResponseClass=\"Success\">\
<m:ResponseCode>NoError</m:ResponseCode></m:CreateFolderResponseMessage></m:ResponseMessages></m:CreateFolderResponse>"));
        }
        let (code, kind, mut out) = ews_route(req);
        if flag.load(Ordering::SeqCst) && body.contains("<m:FindFolder") {
            out = out.replace(
                "</t:Folders>",
                "<t:Folder><t:FolderId Id=\"NEW\"/><t:ParentFolderId Id=\"ROOT\"/><t:FolderClass>IPF.Note</t:FolderClass>\
<t:DisplayName>Receipts</t:DisplayName><t:TotalCount>0</t:TotalCount><t:UnreadCount>0</t:UnreadCount></t:Folder></t:Folders>",
            );
        }
        (code, kind, out)
    })
    .await;
    let e = engine();
    let cfg = suggest_ews_account("me@corp.example".into(), "ews1".into(), format!("{url}/EWS/Exchange.asmx"));
    e.add_account(cfg, "secret".into()).await.unwrap();
    e.sync_mailboxes("ews1".into()).await.unwrap();

    let made = e.create_mailbox("ews1".into(), "Receipts".into()).await.unwrap();
    assert_eq!(made.name, "Receipts");
    assert!(seen.lock().unwrap().join("\n").contains("<t:DisplayName>Receipts</t:DisplayName>"));
    // Asking again does not create a second one.
    let before = seen.lock().unwrap().iter().filter(|r| r.contains("<m:CreateFolder>")).count();
    e.create_mailbox("ews1".into(), "receipts".into()).await.unwrap();
    assert_eq!(seen.lock().unwrap().iter().filter(|r| r.contains("<m:CreateFolder>")).count(), before);
}

#[tokio::test]
async fn a_graph_folder_can_be_created_and_then_shows_up() {
    use std::sync::atomic::{AtomicBool, Ordering};
    let made = Arc::new(AtomicBool::new(false));
    let flag = made.clone();
    let (url, seen) = server(move |req| {
        let line = req.lines().next().unwrap_or("");
        if line.starts_with("POST /me/mailFolders ") {
            flag.store(true, Ordering::SeqCst);
            return (201, "application/json", r#"{"id":"F-NEW","displayName":"Receipts"}"#.into());
        }
        let (code, kind, mut out) = graph_route(req);
        if flag.load(Ordering::SeqCst) && line.starts_with("GET /me/mailFolders?") {
            let at = out.rfind(']').unwrap();
            out.insert_str(at, r#",{"id":"F-NEW","displayName":"Receipts","totalItemCount":0,"unreadItemCount":0,"childFolderCount":0}"#);
        }
        (code, kind, out)
    })
    .await;
    let e = engine();
    let mut cfg = suggest_graph_account("me@contoso.example".into(), "g1".into());
    cfg.jmap_url = url;
    e.add_account(cfg, format!("\u{1}xoauth2\u{1}{}", "tok123")).await.unwrap();
    e.sync_mailboxes("g1".into()).await.unwrap();

    let made = e.create_mailbox("g1".into(), "Receipts".into()).await.unwrap();
    assert_eq!(made.name, "Receipts");
    let log = seen.lock().unwrap().join("\n=====\n");
    assert!(log.contains("POST /me/mailFolders") && log.contains("\"displayName\":\"Receipts\""));
}

// MARK: - NTLM

/// An Exchange that refuses Basic and wants NTLM: opening, challenge, answer.
#[tokio::test]
async fn an_ews_server_wanting_ntlm_is_signed_in_with_ntlm() {
    use base64::Engine as _;
    let b64e = base64::engine::general_purpose::STANDARD;
    let seen: Seen = Arc::new(Mutex::new(vec![]));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let log = seen.clone();
    // Type 2: signature, 2, empty target name, flags, challenge, reserved, empty target info.
    let mut challenge = b"NTLMSSP\0".to_vec();
    challenge.extend_from_slice(&2u32.to_le_bytes());
    challenge.extend_from_slice(&[0, 0, 0, 0, 48, 0, 0, 0]);
    challenge.extend_from_slice(&0xa288_8205u32.to_le_bytes());
    challenge.extend_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]);
    challenge.extend_from_slice(&[0; 8]);
    challenge.extend_from_slice(&[0, 0, 0, 0, 48, 0, 0, 0]);
    let challenge = b64e.encode(challenge);
    tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else { return };
            let (log, challenge) = (log.clone(), challenge.clone());
            tokio::spawn(async move {
                let mut buf = vec![0u8; 1 << 20];
                let mut got = 0;
                loop {
                    let n = s.read(&mut buf[got..]).await.unwrap_or(0);
                    if n == 0 {
                        break;
                    }
                    got += n;
                    let text = String::from_utf8_lossy(&buf[..got]).to_string();
                    if let Some(end) = text.find("\r\n\r\n") {
                        let len = text[..end]
                            .lines()
                            .find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap_or(0)))
                            .unwrap_or(0);
                        if got >= end + 4 + len {
                            break;
                        }
                    }
                }
                let req = String::from_utf8_lossy(&buf[..got]).to_string();
                log.lock().unwrap().push(req.clone());
                let auth = req
                    .lines()
                    .find_map(|l| l.strip_prefix("authorization: ").or_else(|| l.strip_prefix("Authorization: ")))
                    .unwrap_or("")
                    .trim()
                    .to_string();
                let message = auth.strip_prefix("NTLM ").and_then(|b| base64::engine::general_purpose::STANDARD.decode(b).ok());
                let reply = match message.as_deref().and_then(|m| m.get(8..12)) {
                    // The opening: here is a challenge.
                    Some(t) if t == 1u32.to_le_bytes() => format!(
                        "HTTP/1.1 401 X\r\nWWW-Authenticate: NTLM {challenge}\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
                    ),
                    // The answer: in, if it names the user.
                    Some(t) if t == 3u32.to_le_bytes() => {
                        let (code, ctype, body) = ews_route(&req);
                        format!("HTTP/1.1 {code} X\r\ncontent-type: {ctype}\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}", body.len())
                    }
                    _ => "HTTP/1.1 401 X\r\nWWW-Authenticate: Negotiate\r\nWWW-Authenticate: NTLM\r\ncontent-length: 0\r\nconnection: close\r\n\r\n".to_string(),
                };
                let _ = s.write_all(reply.as_bytes()).await;
            });
        }
    });
    let e = engine();
    let mut cfg = suggest_ews_account("anna@corp.example".into(), "ntlm1".into(), format!("http://{addr}/EWS/Exchange.asmx"));
    cfg.login = "CORP\\anna".into();
    e.add_account(cfg, "secret".into()).await.unwrap();
    let boxes = e.sync_mailboxes("ntlm1".into()).await.unwrap();
    assert!(boxes.iter().any(|b| b.name == "Inbox"));

    let log = seen.lock().unwrap().join("\n=====\n");
    assert!(log.contains("Basic "), "Basic is tried first");
    assert!(log.contains("NTLM TlRMTVNTUAAB") || log.contains("ntlm TlRMTVNTUAAB"), "the opening message");
    let answers = seen.lock().unwrap().iter().filter(|r| r.contains("TlRMTVNTUAAD")).count();
    assert!(answers >= 2, "every request carries its own answer ({answers})");
}

// MARK: - Changing an account

/// Settings that do not change the server keep the cache; ones that do
/// start it over; settings that do not work change nothing.
#[tokio::test]
async fn an_account_can_be_changed_and_a_new_server_starts_its_cache_over() {
    let (url, _) = server(ews_route).await;
    let e = engine();
    let cfg = suggest_ews_account("me@corp.example".into(), "chg1".into(), format!("{url}/EWS/Exchange.asmx"));
    e.add_account(cfg.clone(), "secret".into()).await.unwrap();
    e.sync_mailboxes("chg1".into()).await.unwrap();
    e.sync_messages("chg1".into(), "Inbox".into(), 50).await.unwrap();
    assert_eq!(e.cached_message_count("chg1".into(), "Inbox".into()).unwrap(), 1);

    // A new display name: same server, the cache stays.
    let mut renamed = cfg.clone();
    renamed.display_name = "Mia at work".into();
    e.update_account(renamed, None).await.unwrap();
    assert_eq!(e.cached_message_count("chg1".into(), "Inbox".into()).unwrap(), 1);
    assert_eq!(e.accounts().unwrap().iter().find(|a| a.id == "chg1").unwrap().display_name, "Mia at work");

    // Another server address: the old letters are dropped, to be read again.
    let (url2, _) = server(ews_route).await;
    let mut moved = cfg.clone();
    moved.jmap_url = format!("{url2}/EWS/Exchange.asmx");
    e.update_account(moved.clone(), None).await.unwrap();
    assert_eq!(e.cached_message_count("chg1".into(), "Inbox".into()).unwrap(), 0);
    assert_eq!(e.accounts().unwrap().iter().find(|a| a.id == "chg1").unwrap().jmap_url, moved.jmap_url);
    e.sync_mailboxes("chg1".into()).await.unwrap();
    e.sync_messages("chg1".into(), "Inbox".into(), 50).await.unwrap();
    assert_eq!(e.cached_message_count("chg1".into(), "Inbox".into()).unwrap(), 1);

    // Settings that do not work are refused and change nothing.
    let mut broken = moved.clone();
    broken.jmap_url = "http://127.0.0.1:1/EWS/Exchange.asmx".into();
    assert!(e.update_account(broken, None).await.is_err());
    assert_eq!(e.accounts().unwrap().iter().find(|a| a.id == "chg1").unwrap().jmap_url, moved.jmap_url);
    assert_eq!(e.cached_message_count("chg1".into(), "Inbox".into()).unwrap(), 1);

    // An account that is not there cannot be changed.
    let mut ghost = moved;
    ghost.id = "nope".into();
    assert!(e.update_account(ghost, None).await.is_err());
}

/// Real IIS/Exchange ties NTLM to one TCP connection: the challenge it sends
/// is only good for an answer on the same connection, and it keeps the
/// connection open between the steps (an empty 401, no `connection: close`).
/// This stand-in does the same and checks the proof against the password, so
/// an answer sent on a fresh connection is refused like a wrong password.
#[tokio::test]
async fn ntlm_stays_on_the_connection_that_got_the_challenge() {
    use base64::Engine as _;
    use hmac::{Hmac, Mac};
    use md4::{Digest as _, Md4};
    let utf16 = |s: &str| s.encode_utf16().flat_map(u16::to_le_bytes).collect::<Vec<u8>>();
    let hmac = |k: &[u8], parts: &[&[u8]]| {
        let mut m = <Hmac<md5::Md5> as Mac>::new_from_slice(k).unwrap();
        for p in parts {
            m.update(p);
        }
        m.finalize().into_bytes().to_vec()
    };
    // The key a domain controller would derive for HDS\anna / "Geheim-1".
    let nt_hash = Md4::digest(utf16("Geheim-1")).to_vec();
    let key_for = move |user: &str, domain: &str| hmac(&nt_hash, &[&utf16(&format!("{}{}", user.to_uppercase(), domain))]);

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let ok_answers = Arc::new(Mutex::new(0usize));
    let counted = ok_answers.clone();
    tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else { return };
            let (key_for, counted) = (key_for.clone(), counted.clone());
            tokio::spawn(async move {
                // The challenge this connection was given, if any.
                let mut pending: Option<[u8; 8]> = None;
                let mut buf: Vec<u8> = Vec::new();
                let mut chunk = vec![0u8; 1 << 16];
                loop {
                    // One request off the stream (headers, then content-length bytes).
                    let req = loop {
                        let text = String::from_utf8_lossy(&buf).to_string();
                        if let Some(end) = text.find("\r\n\r\n") {
                            let len = text[..end]
                                .lines()
                                .find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap_or(0)))
                                .unwrap_or(0);
                            if buf.len() >= end + 4 + len {
                                let req = String::from_utf8_lossy(&buf[..end + 4 + len]).to_string();
                                buf.drain(..end + 4 + len);
                                break Some(req);
                            }
                        }
                        let n = s.read(&mut chunk).await.unwrap_or(0);
                        if n == 0 {
                            break None;
                        }
                        buf.extend_from_slice(&chunk[..n]);
                    };
                    let Some(req) = req else { return };
                    // IIS, like the school's server: a POST must say how long its body is.
                    let head = req.split("\r\n\r\n").next().unwrap_or("").to_ascii_lowercase();
                    if head.starts_with("post ") && !head.contains("\r\ncontent-length:") {
                        let _ = s.write_all(b"HTTP/1.1 411 Length Required\r\nContent-Length: 0\r\n\r\n").await;
                        continue;
                    }
                    let msg = req
                        .lines()
                        .find_map(|l| l.strip_prefix("authorization: NTLM ").or_else(|| l.strip_prefix("Authorization: NTLM ")))
                        .and_then(|v| base64::engine::general_purpose::STANDARD.decode(v.trim()).ok());
                    let kind = msg.as_ref().and_then(|m| m.get(8..12)).map(|t| u32::from_le_bytes(t.try_into().unwrap()));
                    let refuse = "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Negotiate\r\nWWW-Authenticate: NTLM\r\nWWW-Authenticate: Basic realm=\"x\"\r\nContent-Length: 0\r\n\r\n".to_string();
                    let reply = match (kind, msg) {
                        (Some(1), _) => {
                            let c: [u8; 8] = rand::random();
                            pending = Some(c);
                            let info = [&[2u8, 0, 6, 0][..], &utf16("HDS"), &[0, 0, 0, 0]].concat();
                            let mut ch = b"NTLMSSP\0".to_vec();
                            ch.extend_from_slice(&2u32.to_le_bytes());
                            ch.extend_from_slice(&[0, 0, 0, 0, 48, 0, 0, 0]);
                            ch.extend_from_slice(&0xa289_8205u32.to_le_bytes());
                            ch.extend_from_slice(&c);
                            ch.extend_from_slice(&[0; 8]);
                            ch.extend_from_slice(&(info.len() as u16).to_le_bytes());
                            ch.extend_from_slice(&(info.len() as u16).to_le_bytes());
                            ch.extend_from_slice(&48u32.to_le_bytes());
                            ch.extend_from_slice(&info);
                            format!("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: NTLM {}\r\nContent-Length: 0\r\n\r\n", base64::engine::general_purpose::STANDARD.encode(ch))
                        }
                        (Some(3), Some(m)) => {
                            let field = |at: usize| {
                                let len = u16::from_le_bytes(m[at..at + 2].try_into().unwrap()) as usize;
                                let off = u32::from_le_bytes(m[at + 4..at + 8].try_into().unwrap()) as usize;
                                m[off..off + len].to_vec()
                            };
                            let (nt, domain, user) = (field(20), field(28), field(36));
                            let text = |b: Vec<u8>| String::from_utf16(&b.chunks(2).map(|c| u16::from_le_bytes([c[0], c[1]])).collect::<Vec<_>>()).unwrap();
                            let good = match pending.take() {
                                Some(c) if nt.len() > 16 => hmac(&key_for(&text(user), &text(domain)), &[&c, &nt[16..]]) == nt[..16],
                                _ => false,
                            };
                            if good {
                                *counted.lock().unwrap() += 1;
                                let (code, ctype, body) = ews_route(&req);
                                format!("HTTP/1.1 {code} OK\r\ncontent-type: {ctype}\r\ncontent-length: {}\r\n\r\n{body}", body.len())
                            } else {
                                refuse
                            }
                        }
                        _ => refuse,
                    };
                    if s.write_all(reply.as_bytes()).await.is_err() {
                        return;
                    }
                }
            });
        }
    });
    let e = engine();
    let mut cfg = suggest_ews_account("anna@corp.example".into(), "ntlm2".into(), format!("http://{addr}/EWS/Exchange.asmx"));
    cfg.login = "HDS\\anna".into();
    e.add_account(cfg, "Geheim-1".into()).await.unwrap();
    let boxes = e.sync_mailboxes("ntlm2".into()).await.unwrap();
    assert!(boxes.iter().any(|b| b.name == "Inbox"));
    assert!(*ok_answers.lock().unwrap() >= 2);

    // A wrong password is still refused.
    let mut bad = suggest_ews_account("anna@corp.example".into(), "ntlm3".into(), format!("http://{addr}/EWS/Exchange.asmx"));
    bad.login = "HDS\\anna".into();
    let err = e.add_account(bad, "falsch".into()).await.unwrap_err().to_string();
    assert!(err.contains("refused"), "{err}");
}

// MARK: - Calendar writes on an Exchange server

/// A calendar on a stand-in Exchange server: a few items, and the requests it was sent.
fn calendar_route(req: &str) -> (u16, &'static str, String) {
    let body = req.split("\r\n\r\n").nth(1).unwrap_or("");
    let xml = "text/xml";
    let ok = |name: &str, inner: &str| {
        (200, xml, soap(&format!(
            "<m:{name}Response><m:ResponseMessages><m:{name}ResponseMessage ResponseClass=\"Success\">\
<m:ResponseCode>NoError</m:ResponseCode>{inner}</m:{name}ResponseMessage></m:ResponseMessages></m:{name}Response>")))
    };
    if body.contains("<m:GetFolder>") && body.contains("Id=\"calendar\"") {
        return ok("GetFolder", "<m:Folders><t:CalendarFolder><t:FolderId Id=\"CAL\"/><t:DisplayName>Calendar</t:DisplayName></t:CalendarFolder></m:Folders>");
    }
    if body.contains("<m:FindFolder") && body.contains("Id=\"calendar\"") {
        return ok("FindFolder", "<m:RootFolder><t:Folders/></m:RootFolder>");
    }
    if body.contains("<m:FindItem") && body.contains("CalendarView") {
        return ok("FindItem", "<m:RootFolder><t:Items>\
<t:CalendarItem><t:ItemId Id=\"SINGLE\"/><t:Subject>Dentist</t:Subject><t:Start>2026-12-22T09:00:00Z</t:Start><t:End>2026-12-22T10:00:00Z</t:End>\
<t:IsAllDayEvent>false</t:IsAllDayEvent><t:Location>Main St</t:Location><t:CalendarItemType>Single</t:CalendarItemType>\
<t:ReminderIsSet>true</t:ReminderIsSet><t:ReminderMinutesBeforeStart>30</t:ReminderMinutesBeforeStart></t:CalendarItem>\
<t:CalendarItem><t:ItemId Id=\"OCC1\"/><t:Subject>Standup</t:Subject><t:Start>2026-12-23T08:00:00Z</t:Start><t:End>2026-12-23T08:15:00Z</t:End>\
<t:IsAllDayEvent>false</t:IsAllDayEvent><t:CalendarItemType>Occurrence</t:CalendarItemType><t:ReminderIsSet>false</t:ReminderIsSet></t:CalendarItem>\
</t:Items></m:RootFolder>");
    }
    if body.contains("<m:GetItem") && body.contains("item:Body") && !body.contains("RecurringMasterItemId") {
        // The list has no notes; the items do.
        return ok("GetItem", "<m:Items><t:CalendarItem><t:ItemId Id=\"SINGLE\"/><t:Body BodyType=\"Text\">Bring the X-rays.\nAsk about the bill.</t:Body></t:CalendarItem></m:Items>");
    }
    if body.contains("<m:GetItem") && body.contains("RecurringMasterItemId") {
        return ok("GetItem", "<m:Items><t:CalendarItem><t:ItemId Id=\"MASTER\"/><t:Start>2026-12-01T08:00:00Z</t:Start><t:End>2026-12-01T08:15:00Z</t:End>\
<t:Recurrence><t:WeeklyRecurrence><t:Interval>1</t:Interval><t:DaysOfWeek>Monday Tuesday</t:DaysOfWeek><t:FirstDayOfWeek>Monday</t:FirstDayOfWeek></t:WeeklyRecurrence>\
<t:NoEndRecurrence><t:StartDate>2026-12-01+01:00</t:StartDate></t:NoEndRecurrence></t:Recurrence></t:CalendarItem></m:Items>");
    }
    if body.contains("<m:CreateItem") {
        return ok("CreateItem", "<m:Items><t:CalendarItem><t:ItemId Id=\"NEW1\" ChangeKey=\"k\"/></t:CalendarItem></m:Items>");
    }
    if body.contains("<m:UpdateItem") {
        return ok("UpdateItem", "<m:Items><t:CalendarItem><t:ItemId Id=\"SAME\" ChangeKey=\"k2\"/></t:CalendarItem></m:Items>");
    }
    if body.contains("<m:DeleteItem") {
        return ok("DeleteItem", "");
    }
    ews_route(req)
}

async fn exchange_calendar() -> (Arc<MailEngine>, Seen, String) {
    let (url, seen) = server(calendar_route).await;
    let e = engine();
    let cfg = suggest_ews_account("me@corp.example".into(), "ews1".into(), format!("{url}/EWS/Exchange.asmx"));
    e.add_account(cfg, "secret".into()).await.unwrap();
    let cals = e.calendar_discover("ews1".into(), format!("{url}/EWS/Exchange.asmx")).await.unwrap();
    let cal = cals.iter().find(|c| c.name == "Calendar").expect("the calendar").clone();
    assert!(!cal.read_only, "an Exchange calendar can be written to");
    (e, seen, cal.id)
}

fn input(cal: &str, href: &str, title: &str, start: i64, end: i64) -> gryonixmailcore::CalendarEventInput {
    gryonixmailcore::CalendarEventInput {
        calendar_id: cal.into(),
        href: href.into(),
        etag: String::new(),
        uid: String::new(),
        title: title.into(),
        location: String::new(),
        notes: String::new(),
        url: String::new(),
        start_unix: start,
        end_unix: end,
        all_day: false,
        time_zone: String::new(),
        rrule: None,
        recurrence_id_unix: None,
        alarm_minutes: None,
        travel_minutes: None,
        attachments_add: vec![],
        attachments_remove: vec![], shows_free: None, alarm2_minutes: None, is_private: None,
    }
}

const DEC22_0900: i64 = 1_797_930_000; // 2026-12-22T09:00:00Z

fn last_request(seen: &Seen, what: &str) -> String {
    seen.lock().unwrap().iter().rev().find(|r| r.contains(what)).cloned().unwrap_or_else(|| panic!("no {what} request was sent"))
}

#[tokio::test]
async fn an_exchange_calendar_is_read_with_its_reminders_and_series() {
    let (e, _, cal) = exchange_calendar().await;
    let events = e.calendar_sync_events("ews1".into(), vec![cal], DEC22_0900 - 86_400, DEC22_0900 + 5 * 86_400).await.unwrap();
    let dentist = events.iter().find(|r| r.title == "Dentist").unwrap();
    assert_eq!((dentist.alarm_minutes, dentist.has_repeat, dentist.location.as_str()), (30, false, "Main St"));
    assert_eq!(dentist.notes, "Bring the X-rays.\nAsk about the bill.", "the notes of an Exchange event are shown");
    let standup = events.iter().find(|r| r.title == "Standup").unwrap();
    assert!(standup.has_repeat && standup.is_instance && standup.recurrence_id_unix == Some(standup.start_unix));
    assert_eq!(standup.alarm_minutes, -1);
}

#[tokio::test]
async fn an_exchange_event_is_created_without_inviting_anyone() {
    let (e, seen, cal) = exchange_calendar().await;
    let mut i = input(&cal, "", "Lunch", DEC22_0900, DEC22_0900 + 3600);
    i.location = "Café <Rosa>".into();
    i.alarm_minutes = Some(15);
    i.time_zone = "Europe/Berlin".into();
    let rec = e.calendar_save_event("ews1".into(), i, gryonixmailcore::CalendarScope::AllEvents).await.unwrap();
    assert_eq!((rec.href.as_str(), rec.title.as_str()), ("NEW1", "Lunch"));
    let req = last_request(&seen, "<m:CreateItem");
    assert!(req.contains("SendMeetingInvitations=\"SendToNone\""), "{req}");
    assert!(req.contains("<t:FolderId Id=\"CAL\"/>") && req.contains("<t:Subject>Lunch</t:Subject>"), "{req}");
    assert!(req.contains("<t:Location>Café &lt;Rosa&gt;</t:Location>"), "{req}");
    assert!(req.contains("<t:Start>2026-12-22T09:00:00Z</t:Start>") && req.contains("<t:End>2026-12-22T10:00:00Z</t:End>"), "{req}");
    assert!(req.contains("<t:ReminderMinutesBeforeStart>15</t:ReminderMinutesBeforeStart>"), "{req}");
    assert!(req.contains("StartTimeZone Id=\"W. Europe Standard Time\""), "{req}");
    assert!(!req.contains("<t:Recurrence>"), "{req}");
}

#[tokio::test]
async fn a_whole_day_exchange_event_and_a_repeating_one_are_written_as_exchange_wants() {
    let (e, seen, cal) = exchange_calendar().await;
    let mut day = input(&cal, "", "Holiday", DEC22_0900, DEC22_0900 + 86_400);
    day.all_day = true;
    e.calendar_save_event("ews1".into(), day, gryonixmailcore::CalendarScope::AllEvents).await.unwrap();
    let req = last_request(&seen, "<m:CreateItem");
    assert!(req.contains("<t:IsAllDayEvent>true</t:IsAllDayEvent>") && req.contains("T00:00:00</t:Start>"), "{req}");
    assert!(req.contains("StartTimeZone Id=\"UTC\""), "{req}");

    let mut weekly = input(&cal, "", "Gym", DEC22_0900, DEC22_0900 + 3600);
    weekly.time_zone = "Europe/Berlin".into();
    weekly.rrule = Some("FREQ=WEEKLY;INTERVAL=2;BYDAY=TU,TH;COUNT=6".into());
    let rec = e.calendar_save_event("ews1".into(), weekly, gryonixmailcore::CalendarScope::AllEvents).await.unwrap();
    assert!(rec.has_repeat);
    let req = last_request(&seen, "<m:CreateItem");
    assert!(req.contains("<t:WeeklyRecurrence><t:Interval>2</t:Interval><t:DaysOfWeek>Tuesday Thursday</t:DaysOfWeek>"), "{req}");
    assert!(req.contains("<t:NumberedRecurrence><t:StartDate>2026-12-22</t:StartDate><t:NumberOfOccurrences>6</t:NumberOfOccurrences>"), "{req}");
}

#[tokio::test]
async fn an_exchange_event_is_changed_in_place_and_empty_notes_do_not_wipe_the_body() {
    let (e, seen, cal) = exchange_calendar().await;
    let mut i = input(&cal, "SINGLE", "Dentist (moved)", DEC22_0900 + 7200, DEC22_0900 + 10_800);
    i.alarm_minutes = Some(-1);
    e.calendar_save_event("ews1".into(), i, gryonixmailcore::CalendarScope::ThisOne).await.unwrap();
    let req = last_request(&seen, "<m:UpdateItem");
    assert!(req.contains("<t:ItemId Id=\"SINGLE\"/>") && req.contains("SendMeetingInvitationsOrCancellations=\"SendToNone\""), "{req}");
    assert!(req.contains("<t:Subject>Dentist (moved)</t:Subject>") && req.contains("<t:Start>2026-12-22T11:00:00Z</t:Start>"), "{req}");
    assert!(req.contains("<t:ReminderIsSet>false</t:ReminderIsSet>"), "{req}");
    assert!(!req.contains("item:Body"), "empty notes must leave the server's body alone: {req}");
}

#[tokio::test]
async fn one_occurrence_all_events_and_the_following_are_three_different_things_on_exchange() {
    use gryonixmailcore::CalendarScope::*;
    let (e, seen, cal) = exchange_calendar().await;
    let slot = DEC22_0900 + 86_400; // the occurrence the person is looking at: 23 December 08:00 UTC was 09:00 here, near enough
    let mut one = input(&cal, "OCC1", "Standup", slot + 3600, slot + 4500);
    one.recurrence_id_unix = Some(slot);
    e.calendar_save_event("ews1".into(), one.clone(), ThisOne).await.unwrap();
    assert!(last_request(&seen, "<m:UpdateItem").contains("<t:ItemId Id=\"OCC1\"/>"));

    // The whole series moves by as much as this occurrence moved: an hour later.
    e.calendar_save_event("ews1".into(), one.clone(), AllEvents).await.unwrap();
    let req = last_request(&seen, "<m:UpdateItem");
    assert!(req.contains("<t:ItemId Id=\"MASTER\"/>") && req.contains("<t:Start>2026-12-01T09:00:00Z</t:Start>"), "{req}");

    // This one and the following: the old series stops the day before, a new one begins.
    e.calendar_save_event("ews1".into(), one, ThisAndFuture).await.unwrap();
    let all = seen.lock().unwrap().join("\n");
    assert!(all.contains("<t:EndDateRecurrence><t:StartDate>2026-12-01</t:StartDate><t:EndDate>2026-12-22</t:EndDate>"), "{all}");
    assert!(last_request(&seen, "<m:CreateItem").contains("<t:WeeklyRecurrence>"));
}

#[tokio::test]
async fn deleting_on_exchange_takes_one_occurrence_the_series_or_its_tail() {
    use gryonixmailcore::CalendarScope::*;
    let (e, seen, cal) = exchange_calendar().await;
    let slot = DEC22_0900 + 86_400;
    e.calendar_delete_event("ews1".into(), cal.clone(), "OCC1".into(), String::new(), Some(slot), ThisOne).await.unwrap();
    let req = last_request(&seen, "<m:DeleteItem");
    assert!(req.contains("<t:ItemId Id=\"OCC1\"/>") && req.contains("SendMeetingCancellations=\"SendToNone\""), "{req}");

    e.calendar_delete_event("ews1".into(), cal.clone(), "OCC1".into(), String::new(), Some(slot), AllEvents).await.unwrap();
    assert!(last_request(&seen, "<m:DeleteItem").contains("<t:ItemId Id=\"MASTER\"/>"));

    e.calendar_delete_event("ews1".into(), cal.clone(), "OCC1".into(), String::new(), Some(slot), ThisAndFuture).await.unwrap();
    assert!(last_request(&seen, "<m:UpdateItem").contains("<t:EndDateRecurrence>"));

    e.calendar_delete_event("ews1".into(), cal, "SINGLE".into(), String::new(), None, ThisOne).await.unwrap();
    assert!(last_request(&seen, "<m:DeleteItem").contains("<t:ItemId Id=\"SINGLE\"/>"));
}

// MARK: - The calendar and To Do of a Microsoft mailbox

const STANDUP: &str = r#""subject":"Standup","isAllDay":false,"isOrganizer":true,"isReminderOn":false,"showAs":"busy","sensitivity":"normal","originalStartTimeZone":"W. Europe Standard Time""#;

fn microsoft_route(req: &str) -> (u16, &'static str, String) {
    let line = req.lines().next().unwrap_or("");
    let json = "application/json";
    let calendar = req.contains("Bearer cal456");
    if line.contains("/me/calendars") || line.contains("/me/events") || line.contains("/me/todo") {
        if !calendar {
            return (403, json, r#"{"error":{"message":"Access is denied"}}"#.into());
        }
    } else {
        return if calendar { (403, json, "{}".into()) } else { graph_route(req) };
    }
    let master = format!(r#"{{"id":"MASTER","iCalUId":"U-M","type":"seriesMaster",{STANDUP},"start":{{"dateTime":"2026-12-21T09:00:00.0000000","timeZone":"UTC"}},"end":{{"dateTime":"2026-12-21T09:15:00.0000000","timeZone":"UTC"}},"attendees":[],
"recurrence":{{"pattern":{{"type":"daily","interval":1}},"range":{{"type":"noEnd","startDate":"2026-12-21","recurrenceTimeZone":"W. Europe Standard Time"}}}}}}"#);
    let occurrence = format!(r#"{{"id":"OCC23","iCalUId":"U-23","type":"occurrence","seriesMasterId":"MASTER",{STANDUP},"start":{{"dateTime":"2026-12-23T09:00:00.0000000","timeZone":"UTC"}},"end":{{"dateTime":"2026-12-23T09:15:00.0000000","timeZone":"UTC"}},"attendees":[]}}"#);
    let meeting = r#"{"id":"MEET","iCalUId":"U-MEET","type":"singleInstance","subject":"Review","isAllDay":false,"isOrganizer":false,"isReminderOn":true,"reminderMinutesBeforeStart":15,"showAs":"tentative","sensitivity":"private",
"body":{"contentType":"text","content":"Agenda; one, two"},"location":{"displayName":"Room 5"},"onlineMeeting":{"joinUrl":"https://teams.example/join"},
"start":{"dateTime":"2026-12-22T09:00:00.0000000","timeZone":"UTC"},"end":{"dateTime":"2026-12-22T10:00:00.0000000","timeZone":"UTC"},"responseStatus":{"response":"notResponded"},
"organizer":{"emailAddress":{"name":"Ann","address":"ann@x.org"}},"attendees":[{"type":"required","status":{"response":"none"},"emailAddress":{"name":"Me","address":"me@contoso.example"}}]}"#;
    let holiday = r#"{"id":"DAY","iCalUId":"U-DAY","type":"singleInstance","subject":"Off","isAllDay":true,"isOrganizer":true,"start":{"dateTime":"2026-12-24T00:00:00.0000000","timeZone":"UTC"},"end":{"dateTime":"2026-12-25T00:00:00.0000000","timeZone":"UTC"}}"#;
    if line.starts_with("GET /me/calendars?") {
        return (200, json, r##"{"value":[{"id":"HOL","name":"Holidays","hexColor":"","canEdit":false},{"id":"CAL","name":"Calendar","hexColor":"#a6d1f5","canEdit":true,"isDefaultCalendar":true}]}"##.into());
    }
    if line.contains("/me/calendars/CAL/calendarView") {
        return (200, json, format!(r#"{{"value":[{meeting},{occurrence},{holiday}]}}"#));
    }
    if line.starts_with("GET /me/events/MASTER") || line.starts_with("PATCH /me/events/MASTER") {
        return (200, json, master);
    }
    if line.starts_with("GET /me/events/OCC23") {
        return (200, json, occurrence);
    }
    if line.contains("/me/events/MEET/") {
        return (202, json, String::new());
    }
    if line.contains("/me/events/MEET") {
        return (200, json, meeting.into());
    }
    if line.starts_with("POST /me/calendars/CAL/events") {
        return (201, json, holiday.replace("DAY", "NEW").replace("\"Off\"", "\"Made\""));
    }
    if line.starts_with("GET /me/todo/lists?") {
        return (200, json, r#"{"value":[{"id":"FLAG","displayName":"Flagged email","wellknownListName":"flaggedEmails"},{"id":"HOME","displayName":"Home","wellknownListName":"none"},{"id":"TASKS","displayName":"Tasks","wellknownListName":"defaultList"}]}"#.into());
    }
    let milk = r#"{"id":"T1","title":"Milk","status":"notStarted","importance":"high","isReminderOn":true,"reminderDateTime":{"dateTime":"2026-12-22T09:00:00.0000000","timeZone":"UTC"},
"dueDateTime":{"dateTime":"2026-12-22T00:00:00.0000000","timeZone":"UTC"},"createdDateTime":"2026-12-01T08:00:00Z","categories":["Shop"],"body":{"content":"Two litres","contentType":"text"},
"checklistItems":[{"id":"S1","displayName":"Oat","isChecked":true,"checkedDateTime":"2026-12-20T08:00:00Z"}]}"#;
    if line.starts_with("GET /me/todo/lists/TASKS/tasks?") {
        return (200, json, format!(r#"{{"value":[{milk},{{"id":"T2","title":"Old","status":"completed","importance":"normal","completedDateTime":{{"dateTime":"2026-11-03T00:00:00.0000000","timeZone":"UTC"}},"body":{{"content":"","contentType":"text"}}}}]}}"#));
    }
    if line.starts_with("PATCH /me/todo/lists/TASKS/tasks/T1 ") {
        return (200, json, milk.replace("\"Milk\"", "\"Oat milk\""));
    }
    if line.contains("/checklistItems") {
        return (200, json, r#"{"id":"S2","displayName":"Soy","isChecked":false}"#.into());
    }
    if line.starts_with("POST /me/todo/lists/TASKS/tasks") {
        return (201, json, r#"{"id":"T9","title":"New","status":"notStarted","importance":"normal"}"#.into());
    }
    if line.starts_with("DELETE") {
        return (204, json, String::new());
    }
    (404, json, r#"{"error":{"message":"no such thing"}}"#.into())
}

async fn microsoft() -> (Arc<MailEngine>, Seen) {
    let (url, seen) = server(microsoft_route).await;
    let e = engine();
    let mut cfg = suggest_graph_account("me@contoso.example".into(), "g1".into());
    cfg.jmap_url = url;
    e.add_account(cfg, "\u{1}xoauth2\u{1}tok123".into()).await.unwrap();
    // Before the person allowed it, the calendar says so and asks the server nothing.
    let refused = e.calendar_discover("g1".into(), String::new()).await.unwrap_err().to_string();
    assert!(refused.contains("allow"), "{refused}");
    e.calendar_unlock("g1".into(), "\u{1}xoauth2\u{1}cal456".into());
    (e, seen)
}

fn sent(seen: &Seen, start: &str) -> serde_json::Value {
    let r = last_request(seen, start);
    assert!(r.starts_with(start), "{r}");
    serde_json::from_str(r.split_once("\r\n\r\n").unwrap().1).unwrap()
}

#[tokio::test]
async fn a_microsoft_mailbox_has_its_calendars_and_lists() {
    let (e, asked) = microsoft().await;
    let all = e.calendar_discover("g1".into(), String::new()).await.unwrap();
    let seen: Vec<_> = all.iter().map(|c| (c.name.as_str(), c.events, c.todos, c.read_only)).collect();
    assert_eq!(seen, [("Calendar", true, false, false), ("Holidays", true, false, true), ("Tasks", false, true, false), ("Home", false, true, false)]);
    assert_eq!(all[0].color_hex, "#A6D1F5");
    // Switching the calendar on asks nothing of the mail, whose own token may have run out.
    let before = asked.lock().unwrap().len();
    let mut cfg = e.accounts().unwrap().remove(0);
    (cfg.use_calendar, cfg.use_reminders) = (true, true);
    e.update_account(cfg, None).await.unwrap();
    assert!(e.accounts().unwrap()[0].use_calendar);
    assert_eq!(asked.lock().unwrap().len(), before);
    // The mail of the same mailbox goes on with its own token.
    assert!(!e.sync_mailboxes("g1".into()).await.unwrap().is_empty());
}

#[tokio::test]
async fn microsoft_events_are_read_written_and_answered() {
    use gryonixmailcore::CalendarScope::*;
    let (e, seen) = microsoft().await;
    e.calendar_discover("g1".into(), String::new()).await.unwrap();
    let day = 86_400;
    let events = e.calendar_sync_events("g1".into(), vec!["CAL".into()], DEC22_0900 - 2 * day, DEC22_0900 + 9 * day).await.unwrap();
    assert_eq!(events.len(), 3, "{events:?}");
    let meet = events.iter().find(|r| r.title == "Review").unwrap();
    assert_eq!((meet.start_unix, meet.end_unix, meet.alarm_minutes, meet.is_private), (DEC22_0900, DEC22_0900 + 3600, 15, true));
    assert_eq!((meet.notes.as_str(), meet.location.as_str(), meet.url.as_str()), ("Agenda; one, two", "Room 5", "https://teams.example/join"));
    assert_eq!((meet.organizer_email.as_str(), meet.attendees[0].status.as_str()), ("ann@x.org", "NEEDS-ACTION"));
    let stand = events.iter().find(|r| r.title == "Standup").unwrap();
    assert!(stand.has_repeat && stand.time_zone == "Europe/Berlin" && stand.recurrence_id_unix == Some(stand.start_unix));
    assert!(events.iter().any(|r| r.title == "Off" && r.all_day && (r.end_unix - r.start_unix - day).abs() <= 3600));

    // New, repeating, in the person's own zone.
    let mut i = input("CAL", "", "Lunch", DEC22_0900, DEC22_0900 + 3600);
    (i.time_zone, i.rrule, i.alarm_minutes) = ("Europe/Berlin".into(), Some("FREQ=WEEKLY;BYDAY=TU".into()), Some(10));
    e.calendar_save_event("g1".into(), i, AllEvents).await.unwrap();
    let b = sent(&seen, "POST /me/calendars/CAL/events");
    assert_eq!(b["start"], serde_json::json!({ "dateTime": "2026-12-22T10:00:00", "timeZone": "W. Europe Standard Time" }));
    assert_eq!((b["recurrence"]["pattern"]["daysOfWeek"][0].as_str(), b["recurrence"]["range"]["startDate"].as_str()), (Some("tuesday"), Some("2026-12-22")));
    assert_eq!(b["reminderMinutesBeforeStart"], 10);

    // Only what was changed is sent: the notes and the time of the meeting are not touched.
    let mut i = input("CAL", "MEET", "Review 2", DEC22_0900, DEC22_0900 + 3600);
    (i.location, i.notes, i.url) = (meet.location.clone(), meet.notes.clone(), meet.url.clone());
    e.calendar_save_event("g1".into(), i, AllEvents).await.unwrap();
    assert_eq!(sent(&seen, "PATCH /me/events/MEET"), serde_json::json!({ "subject": "Review 2" }));

    // The whole series an hour later: from its own first day.
    let mut i = input("CAL", "OCC23", "Standup", stand.start_unix + 3600, stand.end_unix + 3600);
    (i.time_zone, i.recurrence_id_unix) = ("Europe/Berlin".into(), stand.recurrence_id_unix);
    e.calendar_save_event("g1".into(), i.clone(), AllEvents).await.unwrap();
    let b = sent(&seen, "PATCH /me/events/MASTER");
    assert_eq!((b["start"]["dateTime"].as_str(), b["recurrence"]["range"]["startDate"].as_str()), (Some("2026-12-21T11:00:00"), Some("2026-12-21")));

    // From this one on: a new series, and the old one ends the day before.
    e.calendar_save_event("g1".into(), i, ThisAndFuture).await.unwrap();
    let b = sent(&seen, "POST /me/calendars/CAL/events");
    assert_eq!((b["subject"].as_str(), b["recurrence"]["range"]["startDate"].as_str()), (Some("Standup"), Some("2026-12-23")));
    assert_eq!(sent(&seen, "PATCH /me/events/MASTER")["recurrence"]["range"]["endDate"], "2026-12-22");

    // One turn, then all of it.
    e.calendar_sync_events("g1".into(), vec!["CAL".into()], DEC22_0900 - 2 * day, DEC22_0900 + 9 * day).await.unwrap();
    e.calendar_delete_event("g1".into(), "CAL".into(), "OCC23".into(), String::new(), stand.recurrence_id_unix, ThisOne).await.unwrap();
    last_request(&seen, "DELETE /me/events/OCC23");
    e.calendar_delete_event("g1".into(), "CAL".into(), "OCC23".into(), String::new(), stand.recurrence_id_unix, AllEvents).await.unwrap();
    last_request(&seen, "DELETE /me/events/MASTER");

    let a = e.calendar_respond("g1".into(), "CAL".into(), "MEET".into(), vec!["me@contoso.example".into()], "ACCEPTED".into(), "See you".into()).await.unwrap();
    assert_eq!((a.reply_ics.as_str(), a.record.attendees[0].status.as_str()), ("", "ACCEPTED"));
    assert_eq!(sent(&seen, "POST /me/events/MEET/accept"), serde_json::json!({ "comment": "See you", "sendResponse": true }));
}

fn task(r: &gryonixmailcore::ReminderRecord) -> gryonixmailcore::ReminderInput {
    gryonixmailcore::ReminderInput {
        list_id: r.list_id.clone(), href: r.href.clone(), etag: String::new(), uid: r.uid.clone(), title: r.title.clone(), notes: r.notes.clone(), url: r.url.clone(),
        has_due: r.has_due, due_unix: r.due_unix, due_all_day: r.due_all_day, time_zone: r.time_zone.clone(), completed: r.completed, priority: r.priority,
        rrule: r.rrule.clone(), tags: r.tags.clone(), parent_uid: r.parent_uid.clone(), flagged: r.flagged, alarm_minutes: r.alarm_minutes, sort_order: 0,
        has_place: false, place_title: String::new(), place_latitude: 0.0, place_longitude: 0.0, place_radius: 0.0, place_leaving: false,
        assignee: String::new(), assignee_name: String::new(), completed_unix: r.completed_unix, created_unix: r.created_unix,
    }
}

#[tokio::test]
async fn microsoft_tasks_are_read_with_steps_and_finished_ones_and_written() {
    let (e, seen) = microsoft().await;
    e.calendar_discover("g1".into(), String::new()).await.unwrap();
    let all = e.reminder_sync("g1".into(), vec!["TASKS".into()]).await.unwrap();
    assert_eq!(all.len(), 3);
    let milk = all.iter().find(|r| r.title == "Milk").unwrap();
    assert_eq!((milk.due_unix, milk.due_all_day, milk.alarm_minutes, milk.priority), (DEC22_0900, false, 0, 1));
    assert_eq!((milk.notes.as_str(), milk.tags.as_slice()), ("Two litres", &["Shop".to_string()][..]));
    let step = all.iter().find(|r| r.title == "Oat").unwrap();
    assert!(step.completed && step.parent_uid == milk.uid);
    assert!(all.iter().any(|r| r.title == "Old" && r.completed && r.completed_unix > 0));

    let mut i = task(milk);
    i.title = "Oat milk".into();
    e.reminder_save("g1".into(), i.clone()).await.unwrap();
    assert_eq!(sent(&seen, "PATCH /me/todo/lists/TASKS/tasks/T1"), serde_json::json!({ "title": "Oat milk" }));
    e.reminder_set_done("g1".into(), "TASKS".into(), "T1".into(), String::new(), true).await.unwrap();
    assert_eq!(sent(&seen, "PATCH /me/todo/lists/TASKS/tasks/T1"), serde_json::json!({ "status": "completed" }));

    (i.href, i.title, i.rrule) = (String::new(), "New".into(), "FREQ=DAILY".into());
    e.reminder_save("g1".into(), i.clone()).await.unwrap();
    let b = sent(&seen, "POST /me/todo/lists/TASKS/tasks");
    assert_eq!((b["title"].as_str(), b["dueDateTime"]["dateTime"].as_str(), b["isReminderOn"].as_bool()), (Some("New"), Some("2026-12-22T00:00:00"), Some(true)));
    assert_eq!((b["reminderDateTime"]["dateTime"].as_str(), b["recurrence"]["pattern"]["type"].as_str()), (Some("2026-12-22T09:00:00"), Some("daily")));

    (i.parent_uid, i.title) = ("T1".into(), "Soy".into());
    let s = e.reminder_save("g1".into(), i.clone()).await.unwrap();
    assert_eq!((s.href.as_str(), s.parent_uid.as_str()), ("T1/c/S2", "T1"));
    e.reminder_delete("g1".into(), "TASKS".into(), s.href, String::new()).await.unwrap();
    last_request(&seen, "DELETE /me/todo/lists/TASKS/tasks/T1/checklistItems/S2");

    (i.parent_uid, i.flagged) = (String::new(), true);
    assert!(e.reminder_save("g1".into(), i).await.is_err(), "a flag To Do cannot keep is not dropped in silence");
}

// MARK: - Send later

fn to_bob() -> OutgoingMessage {
    OutgoingMessage {
        to: vec!["bob@x.org".into()], cc: vec![], bcc: vec!["hidden@x.org".into()], subject: "Later".into(), body_text: "ok".into(),
        attachments: vec![], in_reply_to: String::new(), references: String::new(), quote_plain: String::new(), quoted_html: String::new(),
        link_cards_html: String::new(), from: String::new(), from_once: false, from_name: String::new(), message_id: String::new(),
        sign: false,
        encrypt: false,
        sealed: None,
    }
}

#[tokio::test]
async fn an_ews_letter_is_left_with_the_server_until_its_time_and_can_be_taken_back() {
    use std::sync::atomic::{AtomicBool, Ordering};
    let gone = Arc::new(AtomicBool::new(false));
    let flag = gone.clone();
    let (url, seen) = server(move |req| {
        if req.contains("message:InternetMessageId") {
            let item = if flag.load(Ordering::SeqCst) { "" } else { "<t:Message><t:ItemId Id=\"HELD\"/></t:Message>" };
            return (200, "text/xml", soap(&format!("<m:FindItemResponse><m:ResponseMessages><m:FindItemResponseMessage ResponseClass=\"Success\">\
<m:ResponseCode>NoError</m:ResponseCode><m:RootFolder><t:Items>{item}</t:Items></m:RootFolder></m:FindItemResponseMessage></m:ResponseMessages></m:FindItemResponse>")));
        }
        if req.contains("<m:DeleteItem") {
            return (200, "text/xml", soap("<m:DeleteItemResponse><m:ResponseMessages><m:DeleteItemResponseMessage ResponseClass=\"Success\">\
<m:ResponseCode>NoError</m:ResponseCode></m:DeleteItemResponseMessage></m:ResponseMessages></m:DeleteItemResponse>"));
        }
        ews_route(req)
    }).await;
    let e = engine();
    e.add_account(suggest_ews_account("me@corp.example".into(), "ews1".into(), format!("{url}/EWS/Exchange.asmx")), "secret".into()).await.unwrap();
    e.sync_mailboxes("ews1".into()).await.unwrap();
    let ticket = e.send_later("ews1".into(), to_bob(), 1_893_456_000).await.unwrap().expect("Exchange holds letters");
    assert!(ticket.starts_with('<') && ticket.ends_with('>'), "{ticket}");
    let req = seen.lock().unwrap().iter().find(|r| r.contains("SendAndSaveCopy")).cloned().unwrap();
    assert!(req.contains("PropertyTag=\"0x3FEF\" PropertyType=\"SystemTime\"/><t:Value>2030-01-01T00:00:00Z</t:Value>"), "{req}");
    assert!(e.cancel_later("ews1".into(), ticket.clone()).await.unwrap());
    assert!(seen.lock().unwrap().iter().any(|r| r.contains("DeleteItem") && r.contains("HELD")));
    gone.store(true, Ordering::SeqCst);
    assert!(!e.cancel_later("ews1".into(), ticket).await.unwrap(), "no longer in Drafts: it went out");
}

#[tokio::test]
async fn a_graph_letter_is_left_with_the_server_until_its_time_and_can_be_taken_back() {
    let (url, seen) = server(|req| {
        let line = req.lines().next().unwrap_or("").to_string();
        let json = "application/json";
        if line.starts_with("POST /me/messages ") {
            return (201, json, r#"{"id":"D1"}"#.into());
        }
        if line.starts_with("GET /me/mailFolders/drafts/messages?") {
            return (200, json, r#"{"value":[{"id":"D1"}]}"#.into());
        }
        graph_route(req)
    }).await;
    let e = engine();
    let mut cfg = suggest_graph_account("me@contoso.example".into(), "g1".into());
    cfg.jmap_url = url;
    e.add_account(cfg, "\u{1}xoauth2\u{1}tok123".into()).await.unwrap();
    e.sync_mailboxes("g1".into()).await.unwrap();
    let ticket = e.send_later("g1".into(), to_bob(), 1_893_456_000).await.unwrap().expect("Exchange holds letters");
    assert!(e.cancel_later("g1".into(), ticket).await.unwrap());
    let log = seen.lock().unwrap().clone();
    let at = |what: &str| log.iter().position(|r| r.starts_with(what)).unwrap_or_else(|| panic!("no {what}"));
    // First the time, then "send": the other way round it would go out at once.
    assert!(at("POST /me/messages ") < at("PATCH /me/messages/D1") && at("PATCH /me/messages/D1") < at("POST /me/messages/D1/send"));
    assert!(log[at("PATCH /me/messages/D1")].contains("SystemTime 0x3FEF") && log[at("PATCH /me/messages/D1")].contains("2030-01-01T00:00:00Z"));
    assert!(at("DELETE /me/messages/D1") > at("POST /me/messages/D1/send"));
}

#[tokio::test]
async fn an_ews_search_asks_all_folders_at_once_and_names_the_folder_of_each_letter() {
    let (url, seen) = server(|req| {
        if !req.contains("<m:FindItem") { return ews_route(req); }
        let item = |id: &str, mid: &str| format!("<m:FindItemResponseMessage ResponseClass=\"Success\"><m:ResponseCode>NoError</m:ResponseCode><m:RootFolder><t:Items>\
<t:Message><t:ItemId Id=\"{id}\"/><t:Subject>S</t:Subject><t:DateTimeReceived>2026-12-12T10:00:00Z</t:DateTimeReceived>\
<t:InternetMessageId>&lt;{mid}&gt;</t:InternetMessageId></t:Message></t:Items></m:RootFolder></m:FindItemResponseMessage>");
        // The answers come in the order of the folders asked; one of them cannot be searched.
        let ids: Vec<&str> = req.split("<m:ParentFolderIds>").nth(1).unwrap().split("Id=\"").skip(1).map(|s| s.split('"').next().unwrap()).collect();
        let answers: String = ids.iter().map(|id| match *id {
            "PROJ" => item("P1", "p@x"),
            "SENT" => item("S1", "s@x"),
            "DRAFTS" => "<m:FindItemResponseMessage ResponseClass=\"Error\"><m:ResponseCode>ErrorAccessDenied</m:ResponseCode></m:FindItemResponseMessage>".into(),
            _ => "<m:FindItemResponseMessage ResponseClass=\"Success\"><m:ResponseCode>NoError</m:ResponseCode><m:RootFolder><t:Items/></m:RootFolder></m:FindItemResponseMessage>".into(),
        }).collect();
        (200, "text/xml", soap(&format!("<m:FindItemResponse><m:ResponseMessages>{answers}</m:ResponseMessages></m:FindItemResponse>")))
    }).await;
    let e = engine();
    e.add_account(suggest_ews_account("me@corp.example".into(), "ews1".into(), format!("{url}/EWS/Exchange.asmx")), "secret".into()).await.unwrap();
    e.sync_mailboxes("ews1".into()).await.unwrap();
    let mut found = e.search_server("ews1".into(), None, "tent <big>".into(), 50).await.unwrap();
    found.sort_by(|a, b| a.message_id.cmp(&b.message_id));
    assert_eq!(found.iter().map(|h| (h.mailbox.as_str(), h.message_id.as_str())).collect::<Vec<_>>(), [("Inbox/Projects", "<p@x>"), ("Sent Items", "<s@x>")]);
    let asked = last_request(&seen, "<m:FindItem");
    assert!(asked.contains("<m:QueryString>tent  big </m:QueryString></m:FindItem>"), "{asked}");
    assert!(asked.find("ParentFolderIds").unwrap() < asked.find("QueryString").unwrap());
    // It can be opened, though it is in no list.
    assert_eq!(e.cached_message_count("ews1".into(), "Sent Items".into()).unwrap(), 0);
    assert!(e.message_body("ews1".into(), found[0].mailbox.clone(), found[0].uid).await.unwrap().text.unwrap().contains("Hello from Exchange"));

    e.find_letter("<s@x>".into()).await.unwrap().unwrap();
    let asked = last_request(&seen, "<m:FindItem");
    assert!(asked.contains("Value=\"&lt;s@x&gt;\"") && asked.find("Restriction").unwrap() < asked.find("SortOrder").unwrap(), "{asked}");
}

#[tokio::test]
async fn a_graph_search_looks_through_the_whole_mailbox() {
    let (url, seen) = server(|req| {
        let line = req.lines().next().unwrap_or("");
        if !line.starts_with("GET /me/messages?") { return graph_route(req); }
        let row = |id: &str, folder: &str| format!(r#"{{"id":"{id}","subject":"S","internetMessageId":"<{id}@x>","receivedDateTime":"2026-12-12T10:00:00Z","parentFolderId":"{folder}"}}"#);
        (200, "application/json", format!(r#"{{"value":[{},{}]}}"#, row("A", "F-SENT"), row("B", "F-NOT-MAIL")))
    }).await;
    let e = engine();
    let mut cfg = suggest_graph_account("me@contoso.example".into(), "g1".into());
    cfg.jmap_url = url;
    e.add_account(cfg, "\u{1}xoauth2\u{1}tok123".into()).await.unwrap();
    e.sync_mailboxes("g1".into()).await.unwrap();
    let found = e.search_server("g1".into(), None, "big tent".into(), 50).await.unwrap();
    assert_eq!(found.iter().map(|h| h.mailbox.as_str()).collect::<Vec<_>>(), ["Sent Items"]);
    assert!(last_request(&seen, "GET /me/messages?").contains("$search=%22big%20tent%22&"));
    e.find_letter("A@x".into()).await.unwrap().unwrap();
    assert!(last_request(&seen, "GET /me/messages?").contains("$filter=internetMessageId%20eq%20%27%3CA%40x%3E%27&"));
}

/// The files of letters nobody opened: Exchange and Graph tell them without the letters themselves.
#[tokio::test]
async fn the_files_of_exchange_letters_are_listed_without_reading_them() {
    let (url, seen) = server(|req| {
        let body = req.split("\r\n\r\n").nth(1).unwrap_or("");
        if body.contains("item:Attachments") {
            return (200, "text/xml", soap(
                "<m:GetItemResponse><m:ResponseMessages><m:GetItemResponseMessage ResponseClass=\"Success\">\
<m:ResponseCode>NoError</m:ResponseCode><m:Items><t:Message><t:ItemId Id=\"ITEM1\"/><t:Attachments>\
<t:FileAttachment><t:AttachmentId Id=\"A1\"/><t:Name>Rechnung &amp; Plan.pdf</t:Name><t:ContentType>application/pdf</t:ContentType><t:Size>52000</t:Size><t:IsInline>false</t:IsInline></t:FileAttachment>\
<t:FileAttachment><t:AttachmentId Id=\"A2\"/><t:Name>logo.png</t:Name><t:ContentType>image/png</t:ContentType><t:Size>9000</t:Size><t:IsInline>true</t:IsInline></t:FileAttachment>\
</t:Attachments></t:Message></m:Items></m:GetItemResponseMessage></m:ResponseMessages></m:GetItemResponse>"));
        }
        let (code, kind, text) = ews_route(req);
        (code, kind, text.replace("<t:HasAttachments>false", "<t:HasAttachments>true"))
    })
    .await;
    let e = engine();
    e.add_account(suggest_ews_account("me@corp.example".into(), "ews1".into(), format!("{url}/EWS/Exchange.asmx")), "secret".into()).await.unwrap();
    lists_one_file(&e, "ews1", "Rechnung & Plan.pdf").await;
    assert!(!seen.lock().unwrap().iter().any(|r| r.contains("IncludeMimeContent")), "no letter was read");

    let (url, seen) = server(|req| {
        if req.lines().next().unwrap_or("").contains("/attachments?") {
            return (200, "application/json", r#"{"value":[{"name":"Vertrag.pdf","contentType":"application/pdf","size":52000,"isInline":false},
{"name":"logo.png","contentType":"image/png","size":9000,"isInline":true}]}"#.into());
        }
        let (code, kind, text) = graph_route(req);
        (code, kind, text.replace("\"hasAttachments\":false", "\"hasAttachments\":true"))
    })
    .await;
    let e = engine();
    let mut cfg = suggest_graph_account("me@contoso.example".into(), "g1".into());
    cfg.jmap_url = url;
    e.add_account(cfg, "\u{1}xoauth2\u{1}tok123".into()).await.unwrap();
    lists_one_file(&e, "g1", "Vertrag.pdf").await;
    assert!(!seen.lock().unwrap().iter().any(|r| r.contains("/$value")), "no letter was read");
}

async fn lists_one_file(e: &MailEngine, account: &str, name: &str) {
    e.sync_mailboxes(account.into()).await.unwrap();
    e.sync_messages(account.into(), "Inbox".into(), 50).await.unwrap();
    assert_eq!(e.look_for_files(account.into(), 100).await.unwrap(), 1);
    let found = e.letter_files(vec![account.into()], String::new(), gryonixmailcore::FileKind::All, 9).unwrap();
    assert_eq!(found.iter().map(|f| f.file.filename.as_str()).collect::<Vec<_>>(), [name], "the logo is no file");
    assert_eq!(e.look_for_files(account.into(), 100).await.unwrap(), 0, "it is known now");
}
