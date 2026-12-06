//! Avoid duplicate terminal replies: server answers queries, clients display only.
#[derive(Default)]
pub struct Filter {
    pending: Vec<u8>,
    kind: u8,
}

#[cfg(test)]
mod tests {
    use super::Filter;

    #[test]
    fn queries_are_suppressed_without_changing_display_bytes_at_any_chunk_boundary() {
        let input = "тест 界\x1b[31mred\x1b[0m\x1b[6n\x1b[c\x1b]10;?\x07\x1b]52;c;Zm9v\x07\x1b]0;title\x07\x1bP$qm\x1b\\END".as_bytes();
        let expected = "тест 界\x1b[31mred\x1b[0m\x1b]0;title\x07END".as_bytes();
        for width in 1..=input.len() {
            let mut filter = Filter::default();
            let mut actual = Vec::new();
            for chunk in input.chunks(width) {
                actual.extend(filter.feed(chunk).unwrap());
            }
            assert_eq!(actual, expected, "chunk width {width}");
        }
    }
}
impl Filter {
    pub fn feed(&mut self, data: &[u8]) -> std::io::Result<Vec<u8>> {
        let mut output = Vec::with_capacity(data.len());
        let mut offset = 0;
        while offset < data.len() {
            // Printable/UTF-8 runs need no state-machine work or byte pushes.
            if self.pending.is_empty() {
                let run = data[offset..]
                    .iter()
                    .position(|&b| b == 27)
                    .unwrap_or(data.len() - offset);
                output.extend_from_slice(&data[offset..offset + run]);
                offset += run;
                if offset == data.len() {
                    break;
                }
            }
            let byte = data[offset];
            offset += 1;
            if self.pending.is_empty() {
                if byte == 27 {
                    self.pending.push(byte);
                    self.kind = 1;
                } else {
                    output.push(byte);
                }
                continue;
            }
            self.pending.push(byte);
            if self.pending.len() > 65536 {
                return Err(std::io::Error::other("terminal control string too large"));
            }
            let complete = match self.kind {
                1 => {
                    self.kind = match byte {
                        b'[' => 2,
                        b']' => 3,
                        b'P' => 4,
                        b'_' => 5,
                        _ => 0,
                    };
                    self.kind == 0
                }
                2 => (0x40..=0x7e).contains(&byte),
                _ => byte == 7 || self.pending.ends_with(b"\x1b\\"),
            };
            if complete {
                let p = &self.pending;
                let query = match self.kind {
                    2 => {
                        (p.ends_with(b"n")
                            && [b"\x1b[5n".as_slice(), b"\x1b[6n", b"\x1b[?6n"]
                                .contains(&p.as_slice()))
                            || p.ends_with(b"c")
                            || p.ends_with(b"$p")
                            || [b"\x1b[14t".as_slice(), b"\x1b[16t", b"\x1b[18t"]
                                .contains(&p.as_slice())
                    }
                    3 => {
                        p.starts_with(b"\x1b]52;")
                            || (p.contains(&b'?')
                                && [b"\x1b]4;".as_slice(), b"\x1b]10;", b"\x1b]11;", b"\x1b]12;"]
                                    .iter()
                                    .any(|prefix| p.starts_with(prefix)))
                    }
                    4 => p.starts_with(b"\x1bP$q"),
                    _ => false,
                };
                if !query {
                    output.extend_from_slice(p);
                }
                self.pending.clear();
                self.kind = 0;
            }
        }
        Ok(output)
    }
}
