//! Contacts of an Exchange mailbox (EWS) and of a Microsoft 365 one (Graph) through the whole engine, against
//! stand-in servers. Nothing here touches a real Microsoft server.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use gryonixmailcore::{contact_has_no_place, contact_photo_stays, suggest_ews_account, suggest_graph_account, ContactPhoto, MailContact, MailEngine, MailError};
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

type Log = Arc<Mutex<Vec<String>>>;

async fn server(route: impl Fn(&str) -> (u16, String) + Send + Sync + 'static) -> (String, Log) {
    let log: Log = Default::default();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let (seen, route) = (log.clone(), Arc::new(route));
    tokio::spawn(async move {
        while let Ok((mut sock, _)) = listener.accept().await {
            let (seen, route) = (seen.clone(), route.clone());
            tokio::spawn(async move {
                let mut buf = Vec::new();
                let mut some = vec![0u8; 65536];
                loop {
                    let n = sock.read(&mut some).await.unwrap_or(0);
                    buf.extend_from_slice(&some[..n]);
                    let text = String::from_utf8_lossy(&buf).to_string();
                    let whole = text.split_once("\r\n\r\n").is_some_and(|(head, _)| {
                        let len = head.lines().find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap())).unwrap_or(0);
                        buf.len() >= head.len() + 4 + len
                    });
                    if n == 0 || whole {
                        break;
                    }
                }
                let req = String::from_utf8_lossy(&buf).to_string();
                seen.lock().unwrap().push(req.clone());
                let (status, body) = route(&req);
                let kind = if body.starts_with('<') { "text/xml" } else { "application/json" };
                let _ = sock.write_all(format!("HTTP/1.1 {status} X\r\ncontent-type: {kind}\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}", body.len()).as_bytes()).await;
            });
        }
    });
    (format!("http://{addr}"), log)
}

fn sent(log: &Log, what: &str) -> Vec<String> {
    log.lock().unwrap().iter().filter(|r| r.contains(what)).map(|r| r.split_once("\r\n\r\n").unwrap().1.to_string()).collect()
}

fn known(cards: &[MailContact]) -> HashMap<String, String> {
    cards.iter().map(|c| (c.href.clone(), c.etag.clone())).collect()
}

fn is_conflict(e: &MailError) -> bool {
    matches!(e, MailError::Protocol { message } if gryonixmailcore::calendar_is_conflict(message.clone()))
}

const CARD: &str = "BEGIN:VCARD\r\nVERSION:3.0\r\nN:Haro;Anna;;Dr.;\r\nFN:Dr. Anna Haro\r\nEMAIL;TYPE=WORK:anna@x.org\r\nTEL;TYPE=CELL:+49 2\r\nEND:VCARD\r\n";

// MARK: - Exchange

const PEOPLE: &str = "<t:GivenName>Anna</t:GivenName><t:CompanyName>Bird &amp; Co</t:CompanyName><t:EmailAddresses><t:Entry Key=\"EmailAddress1\">anna@x.org</t:Entry></t:EmailAddresses>\
<t:PhysicalAddresses><t:Entry Key=\"Home\"><t:City>Bonn</t:City></t:Entry></t:PhysicalAddresses>\
<t:PhoneNumbers><t:Entry Key=\"MobilePhone\">+49 1</t:Entry><t:Entry Key=\"CarPhone\">+49 9</t:Entry><t:Entry Key=\"HomePhone\"/></t:PhoneNumbers>\
<t:Birthday>1980-05-16T22:00:00Z</t:Birthday><t:Surname>Haro</t:Surname>";

/// `key`: the version of the one contact.
fn exchange(key: &Arc<Mutex<String>>, req: &str) -> (u16, String) {
    let body = req.split_once("\r\n\r\n").unwrap().1;
    let key = key.lock().unwrap().clone();
    let ok = |name: &str, inner: &str| {
        (200, format!("<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" xmlns:t=\"t\" xmlns:m=\"m\"><s:Body><m:{name}Response><m:ResponseMessages>\
<m:{name}ResponseMessage ResponseClass=\"Success\"><m:ResponseCode>NoError</m:ResponseCode>{inner}</m:{name}ResponseMessage></m:ResponseMessages></m:{name}Response></s:Body></s:Envelope>"))
    };
    if body.contains("<m:GetFolder>") {
        return ok("GetFolder", "<m:Folders><t:Folder><t:FolderId Id=\"INBOX\"/></t:Folder></m:Folders>");
    }
    if body.contains("<m:FindFolder") {
        return ok("FindFolder", "<m:RootFolder><t:Folders><t:ContactsFolder><t:FolderId Id=\"WORK\"/><t:FolderClass>IPF.Contact</t:FolderClass></t:ContactsFolder>\
<t:ContactsFolder><t:FolderId Id=\"CACHE\"/><t:FolderClass>IPF.Contact.RecipientCache</t:FolderClass></t:ContactsFolder></t:Folders></m:RootFolder>");
    }
    if body.contains("<m:FindItem") {
        assert!(!body.contains("CACHE"), "the lists Exchange keeps for itself are not asked for");
        return if body.contains("Id=\"WORK\"") {
            ok("FindItem", "<m:RootFolder IncludesLastItemInRange=\"true\"><t:Items><t:Contact><t:ItemId Id=\"BOB\" ChangeKey=\"b1\"/></t:Contact></t:Items></m:RootFolder>")
        } else if body.contains("Offset=\"0\"") {
            ok("FindItem", &format!("<m:RootFolder IndexedPagingOffset=\"1\" IncludesLastItemInRange=\"false\"><t:Items><t:Contact><t:ItemId Id=\"ANNA\" ChangeKey=\"{key}\"/></t:Contact></t:Items></m:RootFolder>"))
        } else {
            ok("FindItem", "<m:RootFolder IndexedPagingOffset=\"2\" IncludesLastItemInRange=\"true\"><t:Items><t:DistributionList><t:ItemId Id=\"LIST\" ChangeKey=\"l\"/></t:DistributionList></t:Items></m:RootFolder>")
        };
    }
    if body.contains("<m:GetItem") {
        // One answer for each of those asked for, as Exchange does it.
        let mut items: Vec<String> = Vec::new();
        if body.contains("\"ANNA\"") {
            items.push(format!("<t:Contact><t:ItemId Id=\"ANNA\" ChangeKey=\"{key}\"/><t:Body BodyType=\"Text\">Likes tea</t:Body><t:Attachments><t:FileAttachment>\
<t:AttachmentId Id=\"PIC\"/><t:IsContactPhoto>true</t:IsContactPhoto></t:FileAttachment></t:Attachments>\
<t:ExtendedProperty><t:ExtendedFieldURI PropertyTag=\"0x3a45\" PropertyType=\"String\"/><t:Value>Dr.</t:Value></t:ExtendedProperty>{PEOPLE}</t:Contact>"));
        }
        if body.contains("\"BOB\"") {
            items.push("<t:Contact><t:ItemId Id=\"BOB\" ChangeKey=\"b1\"/><t:DisplayName>Bob</t:DisplayName></t:Contact>".into());
        }
        if body.contains("\"NEW\"") {
            items.push("<t:Contact><t:ItemId Id=\"NEW\" ChangeKey=\"n1\"/><t:GivenName>Anna</t:GivenName></t:Contact>".into());
        }
        let end = "</m:GetItemResponseMessage>";
        let start = "<m:GetItemResponseMessage ResponseClass=\"Success\"><m:ResponseCode>NoError</m:ResponseCode>";
        return ok("GetItem", &items.iter().map(|i| format!("<m:Items>{i}</m:Items>")).collect::<Vec<_>>().join(&format!("{end}{start}")));
    }
    if body.contains("<m:GetAttachment>") {
        return ok("GetAttachment", "<m:Attachments><t:FileAttachment><t:AttachmentId Id=\"PIC\"/><t:Content>AQID</t:Content></t:FileAttachment></m:Attachments>");
    }
    let done = |name: &str, id: &str| ok(name, &format!("<m:Items><t:Contact><t:ItemId Id=\"{id}\" ChangeKey=\"k9\"/></t:Contact></m:Items>"));
    match body {
        b if b.contains("<m:CreateItem>") => done("CreateItem", "NEW"),
        b if b.contains("<m:UpdateItem") => done("UpdateItem", "ANNA"),
        b if b.contains("<m:DeleteItem") => ok("DeleteItem", ""),
        b if b.contains("<m:CreateAttachment>") => ok("CreateAttachment", ""),
        b if b.contains("<m:DeleteAttachment>") => ok("DeleteAttachment", "<m:RootItemId RootItemId=\"ANNA\" RootItemChangeKey=\"k10\"/>"),
        _ => (500, String::new()),
    }
}

async fn exchange_mailbox() -> (Arc<MailEngine>, Log, Arc<Mutex<String>>) {
    let key = Arc::new(Mutex::new("a1".to_string()));
    let at = key.clone();
    let (url, log) = server(move |r| exchange(&at, r)).await;
    let e = MailEngine::new(":memory:".into()).unwrap();
    e.add_account(suggest_ews_account("me@corp.example".into(), "a".into(), format!("{url}/EWS/Exchange.asmx")), "secret".into()).await.unwrap();
    (e, log, key)
}

#[tokio::test]
async fn an_exchange_mailbox_has_its_contacts_and_only_the_changed_are_read_again() {
    let (e, log, key) = exchange_mailbox().await;
    let first = e.mail_contacts("a".into(), HashMap::new()).await.unwrap();
    assert_eq!(first.hrefs, ["ANNA", "BOB"]);
    assert!(!first.home.is_empty());
    let anna = &first.fresh[0].vcard;
    for l in ["N:Haro;Anna;;Dr.;", "ORG:Bird & Co", "EMAIL;TYPE=INTERNET:anna@x.org", "TEL;TYPE=CELL:+49 1", "item1.TEL:+49 9", "item1.X-ABLabel:car", "ADR;TYPE=HOME:;;;Bonn;;;", "BDAY:1980-05-17", "NOTE:Likes tea", "PHOTO;ENCODING=b;TYPE=JPEG:AQID"] {
        assert!(anna.contains(&format!("{l}\r\n")), "{l} in {anna}");
    }
    assert!(first.fresh[1].vcard.contains("FN:Bob\r\n") && !first.fresh[1].vcard.contains("PHOTO"));

    log.lock().unwrap().clear();
    let again = e.mail_contacts("a".into(), known(&first.fresh)).await.unwrap();
    assert!(again.fresh.is_empty() && again.hrefs.len() == 2 && sent(&log, "<m:GetItem").is_empty());
    *key.lock().unwrap() = "a2".into();
    let changed = e.mail_contacts("a".into(), known(&first.fresh)).await.unwrap();
    assert_eq!(changed.fresh.iter().map(|c| (c.href.as_str(), c.etag.as_str())).collect::<Vec<_>>(), [("ANNA", "a2")]);
}

#[tokio::test]
async fn an_exchange_contact_is_changed_only_where_it_differs() {
    let (e, log, key) = exchange_mailbox().await;
    let anna = e.mail_contacts("a".into(), HashMap::new()).await.unwrap().fresh.remove(0);
    let card = anna.vcard.replace("+49 1\r\n", "+49 2\r\n").replace("ADR;TYPE=HOME:;;;Bonn;;;\r\n", "").replace("N:Haro;", "N:Smith;");
    e.put_mail_contact("a".into(), "contacts".into(), Some(anna.clone()), card.clone(), ContactPhoto::Set { jpeg: vec![9; 4] }).await.unwrap();
    let update = sent(&log, "<m:UpdateItem").remove(0);
    assert!(update.contains("NeverOverwrite") && update.contains("ChangeKey=\"a1\""));
    for part in [
        "<t:DeleteItemField><t:IndexedFieldURI FieldURI=\"contacts:PhysicalAddress:City\" FieldIndex=\"Home\"/></t:DeleteItemField>",
        "<t:IndexedFieldURI FieldURI=\"contacts:PhoneNumber\" FieldIndex=\"MobilePhone\"/><t:Contact><t:PhoneNumbers><t:Entry Key=\"MobilePhone\">+49 2</t:Entry></t:PhoneNumbers></t:Contact>",
        "<t:Surname>Smith</t:Surname>",
        "<t:DisplayName>Anna Smith</t:DisplayName>",
        "<t:FileAs>Smith, Anna</t:FileAs>",
    ] {
        assert!(update.contains(part), "{part} in {update}");
    }
    assert_eq!(update.matches("ItemField>").count(), 10, "nothing else: {update}");
    assert!(sent(&log, "<m:DeleteAttachment>")[0].contains("PIC"));
    let picture = &sent(&log, "<m:CreateAttachment>")[0];
    assert!(picture.contains("ChangeKey=\"k10\"") && picture.contains("<t:IsContactPhoto>true</t:IsContactPhoto><t:Content>CQkJCQ==</t:Content>"), "{picture}");

    *key.lock().unwrap() = "a2".into();
    let clash = e.put_mail_contact("a".into(), "contacts".into(), Some(anna.clone()), card, ContactPhoto::Keep).await.unwrap_err();
    assert!(is_conflict(&clash), "{clash}");
    assert!(is_conflict(&e.drop_mail_contact("a".into(), "ANNA".into(), "a1".into()).await.unwrap_err()));
    assert_eq!(sent(&log, "<m:UpdateItem").len(), 1);
    assert!(sent(&log, "<m:DeleteItem").is_empty());
    e.drop_mail_contact("a".into(), "ANNA".into(), "a2".into()).await.unwrap();
    assert!(sent(&log, "<m:DeleteItem")[0].contains("MoveToDeletedItems"));
}

#[tokio::test]
async fn a_new_exchange_contact_has_its_fields_in_the_order_of_the_schema() {
    let (e, log, _) = exchange_mailbox().await;
    let made = e.put_mail_contact("a".into(), "contacts".into(), None, CARD.replace("END:", "BDAY:1980-05-17\r\nORG:Bird;Team\r\nTITLE:Lead\r\nEND:"), ContactPhoto::Keep).await.unwrap();
    assert_eq!((made.href.as_str(), made.etag.as_str()), ("NEW", "n1"));
    let create = sent(&log, "<m:CreateItem>").remove(0);
    let order = ["0x3A45", "<t:FileAs>", "<t:DisplayName>", "<t:GivenName>", "<t:CompanyName>", "<t:EmailAddresses>", "<t:PhoneNumbers>", "<t:Birthday>1980-05-17T11:59:00Z", "<t:Department>", "<t:JobTitle>", "<t:Surname>"];
    let at: Vec<usize> = order.iter().map(|o| create.find(o).unwrap_or_else(|| panic!("{o} in {create}"))).collect();
    assert!(at.windows(2).all(|w| w[0] < w[1]), "{create}");
    let many = CARD.replace("END:", "EMAIL:b@x\r\nEMAIL:c@x\r\nEMAIL:d@x\r\nEND:");
    let MailError::Protocol { message } = e.put_mail_contact("a".into(), "contacts".into(), None, many, ContactPhoto::Keep).await.unwrap_err() else { panic!() };
    assert_eq!(contact_has_no_place(message).as_deref(), Some("d@x"));
    assert_eq!(sent(&log, "<m:CreateItem>").len(), 1, "and nothing was saved without it");
}

// MARK: - Microsoft 365

fn microsoft(people: &Arc<Mutex<Vec<Value>>>, slow: &Arc<Mutex<bool>>, req: &str) -> (u16, String) {
    let mut people = people.lock().unwrap();
    let mut line = req.split_whitespace();
    let (method, path) = (line.next().unwrap(), line.next().unwrap());
    let path = path.split('?').next().unwrap();
    let body: Value = serde_json::from_str(req.split_once("\r\n\r\n").unwrap().1).unwrap_or(Value::Null);
    if path == "/me" || path.starts_with("/me/mailFolders") {
        return (200, json!({ "id": "inbox", "value": [] }).to_string());
    }
    assert!(req.contains("Bearer people"), "the contacts have a token of their own: {req}");
    let list = |v: Vec<Value>| (200, json!({ "value": v }).to_string());
    match (method, path) {
        ("GET", "/me/contacts") => list(people.iter().filter(|p| p["id"] != "B=1").cloned().collect()),
        ("GET", "/me/contactFolders") => list(vec![json!({ "id": "F1" })]),
        ("GET", "/me/contactFolders/F1/contacts") => list(people.iter().filter(|p| p["id"] == "B=1").cloned().collect()),
        ("GET", "/me/contactFolders/F1/childFolders") => list(vec![]),
        ("POST", "/$batch") => {
            let busy = std::mem::take(&mut *slow.lock().unwrap());
            let all: Vec<Value> = body["requests"].as_array().unwrap().iter().map(|r| {
                let has = r["url"] == "/me/contacts/A/photo/$value";
                if busy { json!({ "id": r["id"], "status": 429 }) } else if has { json!({ "id": r["id"], "status": 200, "body": "AQID" }) } else { json!({ "id": r["id"], "status": 404 }) }
            }).collect();
            (200, json!({ "responses": all }).to_string())
        }
        ("POST", "/me/contacts") => {
            let mut new = body;
            new["id"] = json!("N");
            new["changeKey"] = json!("n1");
            people.push(new.clone());
            (201, new.to_string())
        }
        (_, p) => {
            let id = p.trim_start_matches("/me/contacts/").split('/').next().unwrap().to_string();
            let Some(i) = people.iter().position(|p| p["id"] == id.as_str()) else { return (404, "{}".into()) };
            match method {
                "PATCH" => {
                    for (k, v) in body.as_object().unwrap() {
                        people[i][k] = v.clone();
                    }
                    people[i]["changeKey"] = json!("changed");
                }
                "DELETE" => { people.remove(i); return (204, String::new()); }
                _ => {}
            }
            (200, people[i].to_string())
        }
    }
}

type People = Arc<Mutex<Vec<Value>>>;

async fn microsoft_mailbox() -> (Arc<MailEngine>, Log, People, Arc<Mutex<bool>>) {
    let people: People = Arc::new(Mutex::new(vec![
        json!({ "id": "A", "changeKey": "a1", "title": "Dr.", "givenName": "Anna", "surname": "Haro", "mobilePhone": "+49 1", "homePhones": ["5", "6"], "businessPhones": [],
                "emailAddresses": [{ "name": "Anna at work", "address": "anna@x.org" }], "homeAddress": { "city": "Bonn" }, "businessAddress": {}, "birthday": "1980-05-17T11:59:00Z", "personalNotes": "Likes tea" }),
        json!({ "id": "B=1", "changeKey": "b1", "displayName": "Bob", "emailAddresses": [], "homePhones": [], "businessPhones": [] }),
    ]));
    let slow = Arc::new(Mutex::new(false));
    let (p, s) = (people.clone(), slow.clone());
    let (url, log) = server(move |r| microsoft(&p, &s, r)).await;
    let e = MailEngine::new(":memory:".into()).unwrap();
    let mut config = suggest_graph_account("me@contoso.example".into(), "g".into());
    config.jmap_url = url;
    e.add_account(config, "\u{1}xoauth2\u{1}mail".into()).await.unwrap();
    assert!(matches!(e.mail_contacts("g".into(), HashMap::new()).await, Err(MailError::Auth { .. })), "not before the person allowed it");
    e.contacts_unlock("g".into(), "\u{1}xoauth2\u{1}people".into());
    (e, log, people, slow)
}

#[tokio::test]
async fn a_microsoft_mailbox_has_its_contacts_of_every_folder() {
    let (e, _, people, slow) = microsoft_mailbox().await;
    *slow.lock().unwrap() = true;
    let first = e.mail_contacts("g".into(), HashMap::new()).await.unwrap();
    assert_eq!(first.hrefs, ["A", "B=1"]);
    for l in ["N:Haro;Anna;;Dr.;", "EMAIL;TYPE=INTERNET:anna@x.org", "TEL;TYPE=CELL:+49 1", "TEL;TYPE=HOME:6", "ADR;TYPE=HOME:;;;Bonn;;;", "BDAY:1980-05-17", "NOTE:Likes tea", "PHOTO;ENCODING=b;TYPE=JPEG:AQID"] {
        assert!(first.fresh[0].vcard.contains(&format!("{l}\r\n")), "{l} in {}", first.fresh[0].vcard);
    }
    assert!(first.fresh[1].vcard.contains("FN:Bob\r\n"));
    people.lock().unwrap()[1]["changeKey"] = json!("b2");
    let again = e.mail_contacts("g".into(), known(&first.fresh)).await.unwrap();
    assert_eq!(again.fresh.iter().map(|c| c.href.as_str()).collect::<Vec<_>>(), ["B=1"]);
}

#[tokio::test]
async fn a_microsoft_contact_is_written_only_where_it_differs() {
    let (e, log, people, _) = microsoft_mailbox().await;
    let anna = e.mail_contacts("g".into(), HashMap::new()).await.unwrap().fresh.remove(0);
    let put = |was: Option<MailContact>, card: String, photo| e.put_mail_contact("g".into(), "contacts".into(), was, card, photo);
    let card = anna.vcard.replace("TEL;TYPE=HOME:5\r\n", "").replace("TEL;TYPE=CELL:+49 1\r\n", "").replace("END:VCARD", "EMAIL:new@x.org\r\nEND:VCARD");
    let stays = put(Some(anna.clone()), card.clone(), ContactPhoto::Remove).await.unwrap_err();
    assert!(matches!(&stays, MailError::Protocol { message } if contact_photo_stays(message.clone())), "{stays}");
    assert!(sent(&log, "PATCH ").is_empty());
    let now = put(Some(anna.clone()), card.clone(), ContactPhoto::Set { jpeg: vec![0x31; 3] }).await.unwrap();
    assert_eq!(now.etag, "changed");
    let patch: Value = serde_json::from_str(&sent(&log, "PATCH ")[0]).unwrap();
    assert_eq!(patch, json!({ "mobilePhone": null, "homePhones": ["6"], "emailAddresses": [{ "name": "Anna at work", "address": "anna@x.org" }, { "name": "new@x.org", "address": "new@x.org" }] }));
    assert_eq!(sent(&log, "PUT /me/contacts/A/photo/$value"), ["111"]);
    assert!(is_conflict(&put(Some(anna.clone()), card, ContactPhoto::Keep).await.unwrap_err()));

    let made = put(None, CARD.into(), ContactPhoto::Keep).await.unwrap();
    assert_eq!(made.href, "N");
    let post: Value = serde_json::from_str(&sent(&log, "POST /me/contacts ")[0]).unwrap();
    assert_eq!(post, json!({ "title": "Dr.", "givenName": "Anna", "surname": "Haro", "displayName": "Anna Haro", "fileAs": "Haro, Anna", "mobilePhone": "+49 2",
        "emailAddresses": [{ "name": "anna@x.org", "address": "anna@x.org" }] }));

    assert!(is_conflict(&e.drop_mail_contact("g".into(), "A".into(), "a1".into()).await.unwrap_err()));
    e.drop_mail_contact("g".into(), "B=1".into(), "b1".into()).await.unwrap();
    e.drop_mail_contact("g".into(), "B=1".into(), "b1".into()).await.unwrap();
    assert_eq!(people.lock().unwrap().len(), 2);
}
