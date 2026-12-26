use std::num::NonZeroU32;

use serde::{Deserialize, Serialize};

use crate::protocol::DeliveryMode;

/// What was read back after an action, proving it took effect.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ReadbackEvidence {
    ValueReadback {
        element_id: u32,
        observed_value: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        expected_value: Option<String>,
    },
    CheckedFlipped {
        element_id: u32,
        before: bool,
        after: bool,
    },
    FocusChanged {
        #[serde(skip_serializing_if = "Option::is_none")]
        element_id: Option<u32>,
        #[serde(skip_serializing_if = "Option::is_none")]
        observed_role: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        observed_label: Option<String>,
    },
    TreeMutated {
        changed_nodes: usize,
        added_nodes: usize,
        removed_nodes: usize,
    },
    ScrollChanged {
        element_id: u32,
        #[serde(skip_serializing_if = "Option::is_none")]
        before_scroll: Option<f64>,
        #[serde(skip_serializing_if = "Option::is_none")]
        after_scroll: Option<f64>,
    },
}

/// Structured refusal reasons returned when an action cannot be safely dispatched.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RefusalCode {
    StaleSnapshot,
    StaleElement,
    WindowMoved,
    UserActive,
    BackgroundUnavailable,
    SurfaceIdentityUnproven,
    BlockedApp,
    SecureInput,
    PasswordField,
    LeaseRevoked,
    ScreenLocked,
    BlockedKeyChord,
    SensitiveField,
    TitleBarClick,
    CoveredTarget,
    AppIdentityChanged,
    PermissionDenied,
    ForegroundBusy,
    InvalidCoordinate,
    InvalidAction,
    /// The window is on another macOS Space: only a named control (press, scroll bar, focus + keys) can be reached.
    OffSpace,
}

/// What came of an action. `Confirmed` always carries its evidence, and `Partial` never claims nothing landed.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "effect", rename_all = "snake_case")]
pub enum ActionEffect {
    Confirmed {
        evidence: [ReadbackEvidence; 1],
    },
    Partial {
        delivered_count: NonZeroU32,
        reason: String,
    },
    Unverifiable {
        reason: String,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        delivery_uncertain: bool,
    },
    SuspectedNoop {
        reason: String,
    },
    Refused {
        code: RefusalCode,
        reason: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        covering_window_id: Option<u64>,
    },
}

impl ActionEffect {
    #[must_use]
    pub fn confirmed(item: ReadbackEvidence) -> Self {
        Self::Confirmed { evidence: [item] }
    }

    /// `Partial`, or `Unverifiable` when nothing is known to have landed.
    #[must_use]
    pub fn partial(delivered: u32, reason: impl Into<String>) -> Self {
        match NonZeroU32::new(delivered) {
            Some(delivered_count) => Self::Partial { delivered_count, reason: reason.into() },
            None => Self::unverifiable(reason),
        }
    }

    #[must_use]
    pub fn unverifiable(reason: impl Into<String>) -> Self {
        Self::Unverifiable { reason: reason.into(), delivery_uncertain: false }
    }

    #[must_use]
    pub fn unverifiable_uncertain(reason: impl Into<String>) -> Self {
        Self::Unverifiable { reason: reason.into(), delivery_uncertain: true }
    }

    #[must_use]
    pub fn suspected_noop(reason: impl Into<String>) -> Self {
        Self::SuspectedNoop { reason: reason.into() }
    }

    #[must_use]
    pub fn refused(code: RefusalCode, reason: impl Into<String>) -> Self {
        Self::Refused { code, reason: reason.into(), covering_window_id: None }
    }

    #[must_use]
    pub fn refused_covered(reason: impl Into<String>, covering_window_id: Option<u64>) -> Self {
        Self::Refused { code: RefusalCode::CoveredTarget, reason: reason.into(), covering_window_id }
    }

    #[must_use]
    pub fn is_confirmed(&self) -> bool {
        matches!(self, Self::Confirmed { .. })
    }

    #[must_use]
    pub fn refusal_code(&self) -> Option<RefusalCode> {
        match self {
            Self::Refused { code, .. } => Some(*code),
            _ => None,
        }
    }
}

/// Complete receipt returned by every `act` command.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ActionReceipt {
    pub snapshot_id: String,
    pub lease_id: String,
    pub generation: u64,
    pub delivery_mode: DeliveryMode,
    #[serde(flatten)]
    pub effect: ActionEffect,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub non_replayable_id: Option<String>,
    pub elapsed_ms: u64,
}

/// `text` typed into a field among the `kept` characters that were there before (all but the selection it replaced).
#[derive(Clone, Copy)]
pub struct Typed<'a> {
    pub kept: usize,
    pub text: &'a str,
}

impl Typed<'_> {
    #[must_use]
    pub fn landed_in(&self, observed: &str) -> bool {
        observed.contains(self.text) && observed.chars().count() == self.kept + self.text.chars().count()
    }

    /// How much of the text landed when the field cut it short (a maxlength) and nothing else differs.
    fn landed_prefix(&self, observed: &str) -> Option<NonZeroU32> {
        let n = observed.chars().count().checked_sub(self.kept)?;
        let prefix = self.text.chars().take(n).collect::<String>();
        NonZeroU32::new(u32::try_from(n).ok()?).filter(|_| observed.contains(&prefix) && n < self.text.chars().count())
    }

    /// The same text up to case, space, quote and dash style; never a changed number, a re-split digit run or a
    /// dropped quote.
    fn reformatted_in(&self, observed: &str) -> bool {
        let style = |c: char| match c {
            '‐' | '‑' | '‒' | '–' | '—' | '―' | '−' => '-',
            '`' | '´' | '‘' | '’' | '‚' | '‛' | '′' => '\'',
            '“' | '”' | '„' | '«' | '»' | '″' => '"',
            c => c,
        };
        let fold = |s: &str| {
            let c: Vec<char> = s.chars().map(style).flat_map(char::to_lowercase).collect();
            let digit = |i: usize| c.get(i).is_some_and(char::is_ascii_digit);
            // Whitespace folds away except where it splits two digit runs.
            let keep = |i: usize| {
                !c[i].is_whitespace()
                    || (i > 0 && digit(i - 1) && (i + 1..c.len()).find(|&j| !c[j].is_whitespace()).is_some_and(digit))
            };
            (0..c.len())
                .filter(|&i| keep(i))
                .map(|i| if c[i].is_whitespace() { ' ' } else { c[i] })
                .collect::<String>()
                .replace("--", "-")
        };
        let text = fold(self.text);
        observed.chars().count() >= self.kept && !text.is_empty() && fold(observed).contains(&text)
    }

    /// Judge the typing by reading the field back: confirmed only when it holds what was typed. An unchanged field or
    /// other text pauses a plan (`suspected_noop`, or `partial` when cut short); a reformat (smart quotes,
    /// auto-capitalisation) or no read-back is `unverifiable`.
    #[must_use]
    pub fn judge(&self, element_id: u32, before: Option<&str>, observed: Option<String>) -> ActionEffect {
        let clip = |s: &str| s.chars().take(80).collect::<String>();
        let Some(o) = observed else {
            return ActionEffect::Unverifiable {
                reason: "The field could not be read back after input".to_string(),
                delivery_uncertain: before.is_some(),
            };
        };
        if self.landed_in(&o) {
            return ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
                element_id,
                observed_value: o,
                expected_value: Some(self.text.to_string()),
            });
        }
        let holds = format!("the field holds {:?}, not its old text plus {:?}", clip(&o), clip(self.text));
        match self.landed_prefix(&o) {
            _ if before == Some(o.as_str()) => {
                ActionEffect::suspected_noop(format!("the field did not change; {holds}"))
            }
            Some(delivered_count) => {
                ActionEffect::Partial { delivered_count, reason: format!("only part of the text landed; {holds}") }
            }
            None if self.reformatted_in(&o) => {
                ActionEffect::unverifiable(format!("the app reformatted the text; {holds}"))
            }
            None => ActionEffect::suspected_noop(format!("the text did not land as typed; {holds}")),
        }
    }
}
