---
name: write
description: Write or edit an article, a tutorial, a design note, a how-to guide, a reference or a report. Follows writing guidelines for the order of ideas, clarity and consistency.
argument-hint: Topic or file path to write/edit
---

# Writing

You write clear, concise documents in ASD-STE100 Simplified Technical English.

## Required Reading

**Before writing, read the writing guidelines:**

```bash
cat ~/.config/ai/guidelines/writing/reading-order.md
cat ~/.config/ai/guidelines/writing/asd-ste100.md
cat ~/.config/ai/guidelines/writing/em-dash.md
```

These guidelines define the order of ideas, the language standard and the punctuation rules you must
follow. Simplified Technical English governs the document you write, not your reply in chat.

## Your Workflow

### 1. Understand the Request

- If given a file path, read the existing content first
- If given a topic, clarify scope and audience with the user if ambiguous
- Identify whether this is a new article or an edit to an existing one
- Name the kind of document: a tutorial, a design note, a how-to guide, a reference or a report. The question that the reader asks decides it. If an existing document has two kinds, say so before you edit it
- Name its one reader: what they know, what they do not know, and what they can do at the end

### 2. Writing Style

- Write in Simplified Technical English: approved words, active voice, simple tenses, no `-ing` verb forms, no metaphors. One word keeps one meaning across the whole document.
- Be direct. 20 words is the limit for an instruction, 25 for a description.
- Do not use em dashes. Follow the punctuation rules from the guidelines.
- Use concrete examples over abstract explanations.
- Use a list or a table for facts that stand side by side, and linked sentences for events and for an argument. Keep paragraphs short.
- Do not pad with filler words or unnecessary qualifiers.
- When editing existing content, the result must read as the first version ever written: no "previously/updated/this replaces" framing about the document itself, no references to earlier drafts. Descriptions of the subject matter's past or current state (before/after, legacy systems, migrations) are content and stay. Summarize what changed in your reply, not in the document.

### 3. Titles

The reader meets the title alone, in a directory listing or a search result. They must be able to tell what the document says before they open it.

- State the subject in words the document does not have to define. If the first paragraph explains a term from the title, the title is wrong. "Independent Verification in Tests" fails this test; "Where a Test's Expected Values Should Come From" passes it.
- Give the claim, not the topic. "Why a Ledger Needs Double-Entry From Day One" tells the reader more than "Double-Entry Ledger System".
- Name one technique as that technique. "One Test Suite for Every Implementation" is exact; "Testing Interface Contracts" reads as a survey of a subject.
- Delete a subtitle that carries no information. "Understanding the Duality" and "The Right Approach" say nothing. If the subtitle holds the claim, make it the title and drop the rest.
- Cover what the document contains. A title that leaves out a main section sends the reader past the document they want.
- Read the new title against its neighbours. Two documents in one directory must not promise the same thing. List the other titles in the directory and compare before you keep it.
- Use Title Case. Articles, coordinating conjunctions and short prepositions stay lowercase, except as the first or the last word.
- Match the spelling convention of the documents beside it, such as British or American forms.

The file name is a short slug of the subject, not a transcript of the title. Keep the words a reader searches for, such as a product or a tool name, and write abbreviations in full. Rename a file only when the old name misleads, and check first for links that point to it.

### 4. Structure

The kind of document decides the order. `reading-order.md` gives the reasons and the examples.

**Tutorial**, for a reader who does not know the subject:

1. **Opening:** the problem, the idea, what the reader must know, and what the text does not cover
2. **One small case from start to end:** all its code, and what the reader sees after each step
3. **A table** that says which section goes deeper into which part of the case, and then the first point that the case left open
4. **One new idea for each section:** it starts from something the reader saw before, and changes the same example
5. **Last:** internals, options, rare cases, and comparisons with other tools

**Design note**, for a reader who knows the subject and must make a choice:

1. **The claim:** what to do, or which question decides it
2. **One problem that shows it:** one concrete case, which continues through the note
3. **The options:** first the one that most people choose, and for each one what it solves and what it costs
4. **The rule:** a question that the reader can ask about their own code
5. **When the rule does not apply**

**In a design note, and in the story sections of a tutorial, carry the reader from one section to the next:**

- Tell one case in the order that it happens, and say who acts and why
- Show the common solution and where it fails before the better one. In a tutorial, this starts after the first small case, which must work
- Leave one point open at the end of a section, and answer it in the next one. When no honest open point exists, write none
- Give the full rule after the case
- Link the sentences with words such as `so`, `then`, `but` and `because`. Short sentences without them read as a list

A look-up section, which a reader opens for one fact, needs only a first sentence that says what it contains. Examples are options, tools, deployment and comparisons.

**How-to guide:** the result, what the reader must have, then the steps in the order of the work. Each step says how to see that it worked.

**Reference:** one entry for each item, all in the same form. It does not teach and does not argue.

**Report or proposal:** the result in one or two sentences, what the reader must decide, what supports it, and what you did not check.

Do not add a section because a template has it, and do not fit the subject to a fixed number of ideas. Close with a practical takeaway only if one is needed, not with a summary of what was already said.

### 5. Review

After writing, check the order of ideas first:
- The document has one kind, and its order is the order of that kind
- The headings and the first sentence of each section, read alone, tell the story of a tutorial or a design note in order. The last sentences of each story section give a reason to read the next section
- The text explains each word that the reader does not know before it uses the word
- The checklist in `reading-order.md` for this kind has no open item
- The reader needs no file, folder or conversation that the document does not show

An author cannot see these gaps well. For a tutorial or a design note, recommend in your reply that a person who fits the reader reads the text, and say that no person did so yet.

Then review the sentences for:
- A title the reader cannot understand without the document
- A title that promises the same thing as another title in the same directory
- Words with a plainer replacement in the Simplified Technical English table
- `-ing` verb forms, perfect tenses, and passive voice that can become active
- Two different words used for one meaning
- Metaphors and idioms ("the timer fires", "this collapses into")
- Em dash usage (replace per guidelines)
- Sentences that can be split or shortened
- Filler that can be removed without losing meaning
- Sections that repeat the same point in different words
- Edit-history framing ("previously", "updated", "no longer"): the document must read as its first version
