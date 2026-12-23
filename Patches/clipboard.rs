
// Included in the pinned pasteboard service in the disposable native build.
// Keep ordered representations in memory only. Never flatten rich content to text.
impl PasteboardSnapshot {
    pub fn can_restore(&self) -> bool {
        let mut remaining = 4 * 1024 * 1024;
        self.change_count.is_some() && self.items.iter().all(|item| {
            !item.types.is_empty() && item.types.len() == item.data.len() &&
            item.data.iter().all(|entry| match &entry.payload {
                PasteboardPayload::Inline(bytes) if bytes.len() <= remaining &&
                    item.types.iter().filter(|t| **t == entry.uti).count() == 1 => {
                        remaining -= bytes.len();
                        true
                    }
                _ => false,
            })
        })
    }

    pub fn owns_paste(&self, previous: i64, text: &str) -> bool {
        self.change_count.is_some() && self.change_count == previous.checked_add(1)
            && self.items.len() == 1 && self.text().as_deref() == Some(text)
    }
}

impl<R: ReadWrite> PasteboardServiceClient<R> {
    pub async fn restore_items(&mut self, snapshot: &PasteboardSnapshot) -> Result<(), IdeviceError> {
        if !snapshot.can_restore() {
            return Err(CoreDeviceError::MalformedField("pasteboard items").into());
        }
        let mut items = Vec::new();
        for item in &snapshot.items {
            let mut data = Dictionary::new();
            for entry in &item.data {
                if let PasteboardPayload::Inline(bytes) = &entry.payload {
                    data.insert(entry.uti.clone(), xpc!({ "data": bytes.as_slice() }));
                }
            }
            items.push(xpc!({
                "types": item.types.clone(),
                "data": XPCObject::Dictionary(data),
            }));
        }
        let msg = xpc!({
            "command": "SET",
            "pasteboardName": GENERAL_PASTEBOARD,
            "items": XPCObject::Array(items),
            "sourceMetadata": XPCObject::Null,
        });
        self.inner.send_object(msg, true).await?;
        self.inner.recv().await?;
        Ok(())
    }
}
