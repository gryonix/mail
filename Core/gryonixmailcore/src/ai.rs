//! Letters are only ever read by a model that runs on the device itself (Apple's);
//! the core keeps just the limit on how much of a letter is handed to it.

/// How much of a letter's text is handed to the model, in characters.
pub const MAX_INPUT_CHARS: usize = 20_000;
