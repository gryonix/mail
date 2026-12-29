//! The contacts of an Exchange mailbox: its folder Contacts and those under it.

use base64::Engine as _;

use super::*;
use crate::caldav::CONFLICT;
use crate::contacts::fields::{birthday, birthday_instant, changes, fields, names, Fields, Person, ADDRESSES, EMAILS, PHONES};
use crate::contacts::ContactPhoto;

/// The prefix of a name ("Dr.") can only be written under its number.
const PREFIX: &str = "<t:ExtendedFieldURI PropertyTag=\"0x3A45\" PropertyType=\"String\"/>";

/// The plain places, in the order Exchange insists on inside a contact; `None` stands for the groups
/// (addresses, places, numbers), which come between them.
const PLAIN: [Option<&str>; 11] = [
    Some("GivenName"),
    Some("MiddleName"),
    Some("Nickname"),
    Some("CompanyName"),
    None,
    Some("Birthday"),
    Some("BusinessHomePage"),
    Some("Department"),
    Some("Generation"),
    Some("JobTitle"),
    Some("Surname"),
];

fn id_of(n: roxmltree::Node) -> Option<(String, String)> {
    let id = n.children().find(|c| c.tag_name().name() == "ItemId")?;
    Some((id.attribute("Id")?.to_string(), id.attribute("ChangeKey").unwrap_or("").to_string()))
}

fn plain(key: &str, value: &str) -> String {
    let v = if key == "Birthday" { birthday_instant(value) } else { value.to_string() };
    format!("<t:{key}>{}</t:{key}>", xml_escape(&v))
}

fn entry(key: &str, inner: &str) -> String {
    format!("<t:Entry Key=\"{key}\">{inner}</t:Entry>")
}

/// The field and the element of one place, as a change names them.
fn place(key: &'static str, value: &str) -> (String, String) {
    let v = xml_escape(value);
    if key == "Prefix" {
        return (PREFIX.into(), format!("<t:ExtendedProperty>{PREFIX}<t:Value>{v}</t:Value></t:ExtendedProperty>"));
    }
    if EMAILS.contains(&key) {
        return (indexed("EmailAddress", key), format!("<t:EmailAddresses>{}</t:EmailAddresses>", entry(key, &v)));
    }
    if PHONES.iter().any(|p| p.0 == key) {
        return (indexed("PhoneNumber", key), format!("<t:PhoneNumbers>{}</t:PhoneNumbers>", entry(key, &v)));
    }
    if let Some((which, part)) = key.split_once('.') {
        return (
            indexed(&format!("PhysicalAddress:{part}"), which),
            format!("<t:PhysicalAddresses>{}</t:PhysicalAddresses>", entry(which, &format!("<t:{part}>{v}</t:{part}>"))),
        );
    }
    (format!("<t:FieldURI FieldURI=\"contacts:{key}\"/>"), plain(key, value))
}

fn indexed(field: &str, index: &str) -> String {
    format!("<t:IndexedFieldURI FieldURI=\"contacts:{field}\" FieldIndex=\"{index}\"/>")
}

/// A new contact, every element where the schema wants it.
fn whole(f: &Fields) -> String {
    let mut x = String::new();
    if let Some(p) = f.get("Prefix") {
        x += &place("Prefix", p).1;
    }
    let (shown, sorted) = names(f);
    x += &format!("<t:FileAs>{}</t:FileAs><t:DisplayName>{}</t:DisplayName>", xml_escape(&sorted), xml_escape(&shown));
    for k in PLAIN {
        if let Some(k) = k {
            if let Some(v) = f.get(k) {
                x += &plain(k, v);
            }
            continue;
        }
        let entries = |keys: &mut dyn Iterator<Item = &'static str>| keys.filter_map(|k| f.get(k).map(|v| entry(k, &xml_escape(v)))).collect::<String>();
        let mails = entries(&mut EMAILS.into_iter());
        let places: String = ADDRESSES
            .iter()
            .filter_map(|a| {
                let [street, city, state, zip, country] = a.parts;
                let inner: String = [street, city, state, country, zip]
                    .into_iter()
                    .filter_map(|p| f.get(p).map(|v| (p.split_once('.').unwrap().1, xml_escape(v))))
                    .map(|(n, v)| format!("<t:{n}>{v}</t:{n}>"))
                    .collect();
                (!inner.is_empty()).then(|| entry(a.key, &inner))
            })
            .collect();
        let phones = entries(&mut PHONES.into_iter().map(|p| p.0));
        for (name, inner) in [("EmailAddresses", mails), ("PhysicalAddresses", places), ("PhoneNumbers", phones)] {
            if !inner.is_empty() {
                x += &format!("<t:{name}>{inner}</t:{name}>");
            }
        }
    }
    x
}

fn person(item: roxmltree::Node) -> Option<Person> {
    let (id, version) = id_of(item)?;
    let mut f = Fields::new();
    let mut set = |k: &'static str, v: String| {
        if !v.is_empty() {
            f.insert(k, v);
        }
    };
    for k in PLAIN.into_iter().flatten() {
        let v = child_text(item, k);
        set(k, if k == "Birthday" { birthday(&v).unwrap_or_default() } else { v });
    }
    let title = item.children().find(|n| n.tag_name().name() == "ExtendedProperty").map(|n| child_text(n, "Value")).unwrap_or_default();
    set("Prefix", title);
    let entries = |group: &str| -> Vec<roxmltree::Node> {
        item.children().find(|n| n.tag_name().name() == group).map(|g| g.children().filter(|n| n.tag_name().name() == "Entry").collect()).unwrap_or_default()
    };
    for (group, keys) in [("EmailAddresses", EMAILS.to_vec()), ("PhoneNumbers", PHONES.iter().map(|p| p.0).collect())] {
        for e in entries(group) {
            if let Some(k) = keys.iter().find(|k| e.attribute("Key") == Some(**k)) {
                set(k, e.text().unwrap_or("").trim().to_string());
            }
        }
    }
    for e in entries("PhysicalAddresses") {
        if let Some(a) = ADDRESSES.iter().find(|a| e.attribute("Key") == Some(a.key)) {
            for p in a.parts {
                set(p, child_text(e, p.split_once('.').unwrap().1));
            }
        }
    }
    // Someone who came with one name only, as other programs write them.
    if !["GivenName", "Surname", "CompanyName"].iter().any(|k| f.contains_key(k)) {
        let name = child_text(item, "DisplayName");
        if !name.is_empty() && !name.contains('@') {
            f.insert("GivenName", name);
        }
    }
    Some(Person { id, version, fields: f, note: child_text(item, "Body"), photo: None })
}

/// The answers to a request about several things at once: each with whether it is there. An error is one that is
/// about more than a thing that is gone.
fn answers<'a, 'i>(doc: &'a roxmltree::Document<'i>, kind: &str) -> Result<Vec<Option<roxmltree::Node<'a, 'i>>>, MailError> {
    let mut out = Vec::new();
    for r in doc.descendants().filter(|n| n.tag_name().name() == kind) {
        if r.attribute("ResponseClass") == Some("Success") {
            out.push(Some(r));
        } else if child_text(r, "ResponseCode") == "ErrorItemNotFound" {
            out.push(None);
        } else {
            return Err(response_error_of(r));
        }
    }
    if out.is_empty() { Err(response_error(doc)) } else { Ok(out) }
}

fn changed_meanwhile() -> MailError {
    MailError::Protocol { message: format!("{CONFLICT}this contact was changed on the server meanwhile") }
}

impl Client {
    /// The folders with contacts, the mailbox's own first.
    async fn people_folders(&self) -> Result<Vec<String>, MailError> {
        let own = "<t:DistinguishedFolderId Id=\"contacts\"/>";
        let mut out = vec![own.to_string()];
        let text = self
            .soap(&format!(
                "<m:FindFolder Traversal=\"Deep\"><m:FolderShape><t:BaseShape>IdOnly</t:BaseShape><t:AdditionalProperties>\
<t:FieldURI FieldURI=\"folder:FolderClass\"/></t:AdditionalProperties></m:FolderShape><m:ParentFolderIds>{own}</m:ParentFolderIds></m:FindFolder>"
            ))
            .await?;
        let doc = parse(&text)?;
        // Without the whole list the people of the other folders would look deleted, so an error is one here.
        check(&doc, "FindFolderResponseMessage")?;
        // Exchange keeps lists of its own there (recent addresses, Skype); only the plain kind is the person's.
        for f in doc.descendants().filter(|n| n.tag_name().name() == "ContactsFolder" && child_text(*n, "FolderClass") == "IPF.Contact") {
            if let Some(id) = f.children().find(|n| n.tag_name().name() == "FolderId").and_then(|n| n.attribute("Id")) {
                out.push(format!("<t:FolderId Id=\"{}\"/>", xml_escape(id)));
            }
        }
        Ok(out)
    }

    /// Every contact by its id and version.
    pub(crate) async fn people_marks(&self) -> Result<Vec<(String, String)>, MailError> {
        let mut out = Vec::new();
        for folder in self.people_folders().await? {
            let mut from = 0;
            loop {
                let text = self
                    .soap(&format!(
                        "<m:FindItem Traversal=\"Shallow\"><m:ItemShape><t:BaseShape>IdOnly</t:BaseShape></m:ItemShape>\
<m:IndexedPageItemView MaxEntriesReturned=\"500\" Offset=\"{from}\" BasePoint=\"Beginning\"/><m:ParentFolderIds>{folder}</m:ParentFolderIds></m:FindItem>"
                    ))
                    .await?;
                let doc = parse(&text)?;
                check(&doc, "FindItemResponseMessage")?;
                let Some(root) = doc.descendants().find(|n| n.tag_name().name() == "RootFolder") else { return Err(response_error(&doc)) };
                // Lists of people lie there too; they are not people.
                out.extend(root.descendants().filter(|n| n.tag_name().name() == "Contact").filter_map(id_of));
                let next = root.attribute("IndexedPagingOffset").and_then(|n| n.parse().ok()).unwrap_or(0);
                if root.attribute("IncludesLastItemInRange") != Some("false") || next <= from {
                    break;
                }
                from = next;
            }
        }
        Ok(out)
    }

    /// The people of these ids, with their pictures. Who is gone meanwhile is left out.
    pub(crate) async fn people(&self, ids: &[String]) -> Result<Vec<Person>, MailError> {
        let mut out = Vec::new();
        for some in ids.chunks(50) {
            let list: String = some.iter().map(|i| format!("<t:ItemId Id=\"{}\"/>", xml_escape(i))).collect();
            let text = self
                .soap(&format!(
                    "<m:GetItem><m:ItemShape><t:BaseShape>AllProperties</t:BaseShape><t:BodyType>Text</t:BodyType><t:AdditionalProperties>\
<t:FieldURI FieldURI=\"item:Body\"/><t:FieldURI FieldURI=\"item:Attachments\"/>{PREFIX}</t:AdditionalProperties></m:ItemShape><m:ItemIds>{list}</m:ItemIds></m:GetItem>"
                ))
                .await?;
            let doc = parse(&text)?;
            let mut pictures: Vec<(String, usize)> = Vec::new();
            for r in answers(&doc, "GetItemResponseMessage")?.into_iter().flatten() {
                let Some(item) = r.descendants().find(|n| n.tag_name().name() == "Contact") else { continue };
                let Some(p) = person(item) else { continue };
                if let Some(id) = picture_of(item) {
                    pictures.push((id, out.len()));
                }
                out.push(p);
            }
            for some in pictures.chunks(10) {
                let list: String = some.iter().map(|(id, _)| format!("<t:AttachmentId Id=\"{}\"/>", xml_escape(id))).collect();
                let text = self.soap(&format!("<m:GetAttachment><m:AttachmentIds>{list}</m:AttachmentIds></m:GetAttachment>")).await?;
                let doc = parse(&text)?;
                // In the order asked. One that does not come leaves the person without a picture, not without a card.
                let found = doc.descendants().filter(|n| n.tag_name().name() == "GetAttachmentResponseMessage");
                for (r, (_, at)) in found.zip(some) {
                    let data = r.descendants().find(|n| n.tag_name().name() == "Content").and_then(|n| n.text()).unwrap_or("");
                    let clean: String = data.split_whitespace().collect();
                    out[*at].photo = base64::engine::general_purpose::STANDARD.decode(clean).ok().filter(|p| !p.is_empty());
                }
            }
        }
        Ok(out)
    }

    /// Writes a card, a new person when `was` (id and version) is none. Only what differs from the server is touched.
    pub(crate) async fn put_person(&self, was: Option<(&str, &str)>, vcard: &str, photo: &ContactPhoto) -> Result<Person, MailError> {
        let phones: Vec<&str> = PHONES.iter().map(|p| p.0).collect();
        let (id, mut version) = match was {
            None => {
                let new = fields(vcard, &Fields::new(), &phones)?;
                let text = self
                    .soap(&format!(
                        "<m:CreateItem><m:SavedItemFolderId><t:DistinguishedFolderId Id=\"contacts\"/></m:SavedItemFolderId>\
<m:Items><t:Contact>{}</t:Contact></m:Items></m:CreateItem>",
                        whole(&new)
                    ))
                    .await?;
                let doc = parse(&text)?;
                check(&doc, "CreateItemResponseMessage")?;
                doc.descendants()
                    .find(|n| n.tag_name().name() == "Contact")
                    .and_then(id_of)
                    .ok_or_else(|| MailError::Protocol { message: "Exchange saved the contact but sent no id for it".into() })?
            }
            Some((id, version)) => {
                let now = self.people(&[id.to_string()]).await?.pop().ok_or_else(changed_meanwhile)?;
                if !version.is_empty() && now.version != version {
                    return Err(changed_meanwhile());
                }
                let new = fields(vcard, &now.fields, &phones)?;
                (id.to_string(), self.change_person(&now, &new).await?)
            }
        };
        let old = match (photo, was) {
            (ContactPhoto::Keep, _) | (_, None) => None,
            _ => self.picture_id(&id).await?,
        };
        if let Some(old) = old {
            let text = self
                .soap(&format!("<m:DeleteAttachment><m:AttachmentIds><t:AttachmentId Id=\"{}\"/></m:AttachmentIds></m:DeleteAttachment>", xml_escape(&old)))
                .await?;
            let doc = parse(&text)?;
            check(&doc, "DeleteAttachmentResponseMessage")?;
            if let Some(v) = doc.descendants().find_map(|n| n.attribute("RootItemChangeKey")) {
                version = v.to_string();
            }
        }
        if let ContactPhoto::Set { jpeg } = photo {
            let text = self
                .soap(&format!(
                    "<m:CreateAttachment><m:ParentItemId Id=\"{}\" ChangeKey=\"{}\"/><m:Attachments><t:FileAttachment><t:Name>ContactPicture.jpg</t:Name>\
<t:ContentType>image/jpeg</t:ContentType><t:IsInline>false</t:IsInline><t:IsContactPhoto>true</t:IsContactPhoto><t:Content>{}</t:Content>\
</t:FileAttachment></m:Attachments></m:CreateAttachment>",
                    xml_escape(&id),
                    xml_escape(&version),
                    base64::engine::general_purpose::STANDARD.encode(jpeg)
                ))
                .await?;
            check(&parse(&text)?, "CreateAttachmentResponseMessage")?;
        }
        self.people(&[id]).await?.pop().ok_or_else(|| MailError::NotFound { what: "the contact just saved".into() })
    }

    /// The version after it.
    async fn change_person(&self, now: &Person, new: &Fields) -> Result<String, MailError> {
        let mut list = String::new();
        let mut put = |field: &str, element: Option<String>| match element {
            Some(e) => list += &format!("<t:SetItemField>{field}<t:Contact>{e}</t:Contact></t:SetItemField>"),
            None => list += &format!("<t:DeleteItemField>{field}</t:DeleteItemField>"),
        };
        for (key, value) in changes(&now.fields, new) {
            let (field, element) = place(key, value.as_deref().unwrap_or(""));
            put(&field, value.map(|_| element));
        }
        let (was, is) = (names(&now.fields), names(new));
        if was != is {
            for (k, v) in [("DisplayName", is.0), ("FileAs", is.1)] {
                put(&format!("<t:FieldURI FieldURI=\"contacts:{k}\"/>"), Some(plain(k, &v)));
            }
        }
        if list.is_empty() {
            return Ok(now.version.clone());
        }
        let text = self
            .soap(&format!(
                "<m:UpdateItem MessageDisposition=\"SaveOnly\" ConflictResolution=\"NeverOverwrite\"><m:ItemChanges><t:ItemChange>\
<t:ItemId Id=\"{}\" ChangeKey=\"{}\"/><t:Updates>{list}</t:Updates></t:ItemChange></m:ItemChanges></m:UpdateItem>",
                xml_escape(&now.id),
                xml_escape(&now.version)
            ))
            .await?;
        let doc = parse(&text)?;
        match check(&doc, "UpdateItemResponseMessage") {
            Err(MailError::Protocol { message }) if message.contains("ErrorIrresolvableConflict") => return Err(changed_meanwhile()),
            other => other?,
        }
        Ok(doc.descendants().find(|n| n.tag_name().name() == "Contact").and_then(id_of).map(|i| i.1).unwrap_or_default())
    }

    async fn picture_id(&self, id: &str) -> Result<Option<String>, MailError> {
        let text = self
            .soap(&format!(
                "<m:GetItem><m:ItemShape><t:BaseShape>IdOnly</t:BaseShape><t:AdditionalProperties><t:FieldURI FieldURI=\"item:Attachments\"/></t:AdditionalProperties>\
</m:ItemShape><m:ItemIds><t:ItemId Id=\"{}\"/></m:ItemIds></m:GetItem>",
                xml_escape(id)
            ))
            .await?;
        let doc = parse(&text)?;
        check(&doc, "GetItemResponseMessage")?;
        Ok(doc.descendants().find(|n| n.tag_name().name() == "Contact").and_then(picture_of))
    }

    /// Into Deleted Items. One that is gone already is no error, one that changed is.
    pub(crate) async fn drop_person(&self, id: &str, version: &str) -> Result<(), MailError> {
        let text = self
            .soap(&format!(
                "<m:GetItem><m:ItemShape><t:BaseShape>IdOnly</t:BaseShape></m:ItemShape><m:ItemIds><t:ItemId Id=\"{}\"/></m:ItemIds></m:GetItem>",
                xml_escape(id)
            ))
            .await?;
        let now = {
            let doc = parse(&text)?;
            let found = answers(&doc, "GetItemResponseMessage")?;
            found.into_iter().flatten().next().and_then(|r| r.descendants().find(|n| n.tag_name().name() == "Contact")).and_then(id_of)
        };
        match now {
            None => Ok(()),
            Some((_, v)) if !version.is_empty() && v != version => Err(changed_meanwhile()),
            Some(_) => self.delete_event(id).await,
        }
    }
}

/// The picture among the files of a contact.
fn picture_of(item: roxmltree::Node) -> Option<String> {
    item.descendants()
        .find(|n| n.tag_name().name() == "FileAttachment" && child_text(*n, "IsContactPhoto") == "true")
        .and_then(|n| n.children().find(|c| c.tag_name().name() == "AttachmentId"))
        .and_then(|n| n.attribute("Id"))
        .map(str::to_string)
}
