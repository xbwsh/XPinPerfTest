//! DTX object arguments are binary property lists with NSKeyedArchiver UIDs.
//! Interpret a small data-only subset. Never instantiate a class named by a peer.
use anyhow::{Context, Result, bail, ensure};
use plist::{Dictionary, Uid, Value as P};
use serde_json::{Map, Value};
use std::io::Cursor;

fn dict(entries: &[(&str, P)]) -> P {
    P::Dictionary(
        entries
            .iter()
            .map(|(k, v)| (k.to_string(), v.clone()))
            .collect::<Dictionary>(),
    )
}

struct Encoder(Vec<P>);

impl Encoder {
    fn push(&mut self, object: P) -> P {
        let id = self.0.len();
        self.0.push(object);
        P::Uid(Uid::new(id as u64))
    }

    fn class(&mut self, name: &str) -> P {
        self.push(dict(&[
            ("$classname", name.into()),
            ("$classes", P::Array(vec![name.into(), "NSObject".into()])),
        ]))
    }

    fn add(&mut self, v: &Value, set: bool) -> Result<P> {
        let value = match v {
            Value::Null => return Ok(P::Uid(Uid::new(0))),
            Value::Bool(b) => P::Boolean(*b),
            Value::Number(n) if n.is_f64() => P::Real(n.as_f64().context("DTX real")?),
            Value::Number(n) => n.as_i64().context("DTX integer")?.into(),
            Value::String(s) => P::String(s.clone()),
            Value::Array(items) => {
                let refs = items
                    .iter()
                    .map(|v| self.add(v, false))
                    .collect::<Result<Vec<_>>>()?;
                dict(&[
                    ("$class", self.class(if set { "NSSet" } else { "NSArray" })),
                    ("NS.objects", P::Array(refs)),
                ])
            }
            Value::Object(d) => {
                let mut keys = vec![];
                let mut values = vec![];
                for (key, value) in d {
                    keys.push(self.push(P::String(key.clone())));
                    // CoreProfileSessionTap expects its kernel filters as a set.
                    values.push(self.add(value, key == "kdf2")?);
                }
                dict(&[
                    ("$class", self.class("NSDictionary")),
                    ("NS.keys", P::Array(keys)),
                    ("NS.objects", P::Array(values)),
                ])
            }
        };
        Ok(self.push(value))
    }
}

pub fn encode(value: &Value) -> Result<Vec<u8>> {
    let mut enc = Encoder(vec!["$null".into()]);
    let root = enc.add(value, false)?;
    let plist = dict(&[
        ("$archiver", "NSKeyedArchiver".into()),
        ("$version", 100000i64.into()),
        ("$objects", P::Array(enc.0)),
        ("$top", dict(&[("root", root)])),
    ]);
    let mut bytes = Vec::new();
    plist.to_writer_binary(&mut bytes)?;
    Ok(bytes)
}

struct Decoder<'a> {
    objects: &'a [P],
    budget: usize,
}

impl Decoder<'_> {
    fn visit(&mut self, v: &P, depth: usize) -> Result<Value> {
        ensure!(depth <= 32 && self.budget > 0, "DTX archive too complex");
        self.budget -= 1;
        Ok(match v {
            P::Uid(id) => {
                if id.get() == 0 {
                    return Ok(Value::Null);
                }
                let item = self
                    .objects
                    .get(id.get() as usize)
                    .context("DTX invalid UID")?;
                self.visit(item, depth + 1)?
            }
            P::String(s) => {
                self.budget = self
                    .budget
                    .checked_sub(s.len() / 16)
                    .context("DTX string too long")?;
                Value::String(s.clone())
            }
            P::Boolean(b) => Value::from(*b),
            P::Real(n) => Value::from(*n),
            P::Integer(n) => match n.as_signed() {
                Some(i) => Value::from(i),
                None => Value::from(n.as_unsigned()),
            },
            P::Array(a) => Value::Array(
                a.iter()
                    .map(|v| self.visit(v, depth + 1))
                    .collect::<Result<_>>()?,
            ),
            P::Dictionary(d) => {
                if let Some(items) = d.get("NS.objects").and_then(P::as_array) {
                    if let Some(keys) = d.get("NS.keys").and_then(P::as_array) {
                        ensure!(keys.len() == items.len(), "DTX dictionary mismatch");
                        let mut result = Map::new();
                        for (k, v) in keys.iter().zip(items) {
                            // Sysmontap uses numeric PIDs as dictionary keys.
                            let key = match self.visit(k, depth + 1)? {
                                Value::String(s) => s,
                                Value::Number(n) => n.to_string(),
                                _ => continue,
                            };
                            result.insert(key, self.visit(v, depth + 1)?);
                        }
                        Value::Object(result)
                    } else {
                        Value::Array(
                            items
                                .iter()
                                .map(|o| self.visit(o, depth + 1))
                                .collect::<Result<_>>()?,
                        )
                    }
                } else if let Some(raw) = ["NS.string", "NS.intval", "NS.boolval", "NS.real"]
                    .iter()
                    .find_map(|k| d.get(k))
                {
                    self.visit(raw, depth + 1)?
                } else if d.contains_key("$class") {
                    // Dates, UUIDs and other metadata aren't needed to select a process.
                    Value::Null
                } else {
                    let mut result = Map::new();
                    for (key, v) in d {
                        result.insert(key.clone(), self.visit(v, depth + 1)?);
                    }
                    Value::Object(result)
                }
            }
            _ => Value::Null,
        })
    }
}

pub fn decode(bytes: &[u8]) -> Result<Value> {
    if bytes.is_empty() {
        return Ok(Value::Null);
    }
    if !bytes.starts_with(b"bplist") {
        bail!("Expected DTX property list");
    }
    let p = P::from_reader(Cursor::new(bytes))?;
    let d = p.as_dictionary();
    let objects = d.and_then(|d| d.get("$objects")).and_then(P::as_array);
    let mut decoder = Decoder {
        objects: objects.map(Vec::as_slice).unwrap_or_default(),
        budget: 1_000_000,
    };
    let top = if objects.is_some() {
        d.and_then(|d| d.get("$top"))
            .and_then(P::as_dictionary)
            .and_then(|d| {
                d.get("root")
                    .or_else(|| d.get("NSKeyedArchiveRootObjectKey"))
            })
            .context("DTX missing root")?
    } else {
        &p
    };
    decoder.visit(top, 0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn archive_tap_config() {
        let config =
            json!({"tc":[{"kdf2":[0x31ca0000,0x07000000],"ta":[[0],[2]],"tk":3}],"cpuUsage":true});
        let bytes = encode(&config).unwrap();
        assert_eq!(decode(&bytes).unwrap(), config);
        assert!(bytes.windows(5).any(|w| w == b"NSSet"));
    }
    #[test]
    fn reject_cycles_and_bad_refs() {
        let objs = [P::from("$null"), P::Uid(Uid::new(1))];
        let mut decoder = Decoder {
            objects: &objs,
            budget: 1000,
        };
        assert!(decoder.visit(&objs[1], 0).is_err());
        assert!(decoder.visit(&P::Uid(Uid::new(2)), 0).is_err());
    }
}
