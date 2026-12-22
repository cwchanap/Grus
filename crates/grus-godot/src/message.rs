//! Player-facing sentences kept as template plus values, so Godot can
//! translate each template and fill in the values. `Display` fills the same
//! templates, so the English text the tests read cannot drift from the
//! translatable one. Templates are the keys of `godot/i18n/strings.csv`.

use std::borrow::Cow;
use std::fmt;

use godot::prelude::*;

/// One translatable row with its `{name}` blanks.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Phrase {
    template: Cow<'static, str>,
    /// Separates rows whose English is identical; empty for most.
    context: &'static str,
    args: Vec<(&'static str, Arg)>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Arg {
    /// Numbers: the same in every language.
    Plain(String),
    /// Text Godot translates before filling it in.
    Phrase(Phrase),
}

impl Phrase {
    pub(crate) fn new(template: impl Into<Cow<'static, str>>) -> Self {
        Self {
            template: template.into(),
            context: "",
            args: Vec::new(),
        }
    }

    pub(crate) fn in_context(
        template: impl Into<Cow<'static, str>>,
        context: &'static str,
    ) -> Self {
        Self {
            context,
            ..Self::new(template)
        }
    }

    pub(crate) fn number(mut self, name: &'static str, value: impl fmt::Display) -> Self {
        self.args.push((name, Arg::Plain(value.to_string())));
        self
    }

    pub(crate) fn term(mut self, name: &'static str, value: Phrase) -> Self {
        self.args.push((name, Arg::Phrase(value)));
        self
    }

    fn to_dictionary(&self) -> VarDictionary {
        let mut args = VarDictionary::new();
        for (name, arg) in &self.args {
            match arg {
                Arg::Plain(value) => args.set(*name, &GString::from(value.as_str())),
                Arg::Phrase(phrase) => args.set(*name, &phrase.to_dictionary()),
            }
        }
        let mut dict = VarDictionary::new();
        dict.set("template", &GString::from(self.template.as_ref()));
        dict.set("context", &GString::from(self.context));
        dict.set("args", &args);
        dict
    }
}

impl fmt::Display for Phrase {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut text = self.template.to_string();
        for (name, arg) in &self.args {
            let value = match arg {
                Arg::Plain(value) => value.clone(),
                Arg::Phrase(phrase) => phrase.to_string(),
            };
            text = text.replace(&format!("{{{name}}}"), &value);
        }
        formatter.write_str(&text)
    }
}

/// Phrases shown one after another, e.g. a batch summary and its rejects.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Message(pub(crate) Vec<Phrase>);

impl Message {
    /// Read by `I18n.render` in Godot.
    pub(crate) fn to_array(&self) -> Array<VarDictionary> {
        self.0.iter().map(Phrase::to_dictionary).collect()
    }
}

impl From<Phrase> for Message {
    fn from(phrase: Phrase) -> Self {
        Self(vec![phrase])
    }
}

impl fmt::Display for Message {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.iter().try_for_each(|phrase| phrase.fmt(formatter))
    }
}
