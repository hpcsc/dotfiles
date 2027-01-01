# Show One Small Example First, Then Explain

A person who learns a new subject needs one complete small case first. After that, each detail has a place.
A text that starts with concepts, options or a large example gives the reader parts without the whole.

This guideline governs the order of ideas in a document. `asd-ste100.md` governs the sentences. A text can
obey each sentence rule and still confuse a newcomer, because the order is wrong.

## Choose the Kind of Document First

| Kind | What the reader wants | Order |
| --- | --- | --- |
| Tutorial or explanation | To learn a subject that they do not know | One small example, then one detail at a time |
| How-to guide | To complete a task in a subject that they know | The steps, in the order of the work |
| Reference | To find one fact | The order of the subject, such as one entry for each field |
| Report, proposal, decision or note | To know the result | The result, then what supports it |

One document has one kind. When a text needs two kinds, write two documents and link them, or put the
reference tables at the end.

"Choose One Reader", "Let the Subject Decide the Structure" and "Test With a Reader" apply to all kinds. The
other sections apply to a tutorial or an explanation.

## Choose One Reader

Write down three things before you start: what the reader knows, what they do not know, and what they can do at
the end.

- Say at the start of the text what the reader must know.
- Explain each word of the subject before the text uses it.
- Write for a person who has only this document. Do not refer to a file, a folder or a conversation that they
  cannot open.

Examples:

- Bad: `See example/lib/studio/bookings.ex for the full module.`
- Good: show the module in the text, or say what it does in one sentence.
- Bad: `The producer fetches jobs with SKIP LOCKED.` The text did not explain `producer` or `SKIP LOCKED`.
- Good: `Each queue has one process that takes jobs from the table. Oban calls it the producer.`

## Show One Small Case From Start to End

- Use the smallest case that does a real task. The reader must know why a person wants the result.
- Show all the code of the case, and what the reader sees after each step.
- Leave out failures, options and configuration that the case does not need.
- End with a table that says which later section goes deeper into which part.

Example, for a tutorial about a job queue:

- Bad: processes, then queues, then plugins, then retries, then the first complete job in section 6.
- Good: a member books a class, and the application sends an email. The reader sees the code that inserts the
  job, the row in the table, the worker that runs, and the row after the job. Queues, retries and plugins
  each get a later section.

## Add One New Idea at a Time

- Start each section with one to three sentences that link it to something that the reader saw before.
- Change the same example. A new example makes the reader learn a second situation as well as the new idea.
- Show the problem before the solution. Show a job that charges a member two times, and then explain
  `idempotent`.
- Go from the concrete case to the general rule.
- Show a large module in pieces, each with its reason. Show the whole only when the reader knows each line.

## Put These Last

- Internals, such as the processes that a library starts
- Options and alternatives
- Comparisons with other tools or languages
- Rare cases
- Reference tables

A reader who stops in the middle must have something that works. A comparison helps only a reader who knows the
other tool, so a reader must be able to skip it.

## Let the Subject Decide the Structure

Do not fit the subject to a template. A fixed number of ideas, or a section that each document must have,
makes the writer fill space or cut the subject.

- Bad: each tutorial has a section with the name "Five Ideas", also when the subject has three ideas or eight.
- Good: a section exists because the example needs it at that point.

Delete a section when the text reads the same without it.

## Use a Diagram Only When Words Are Not Enough

| What you show | Form |
| --- | --- |
| A structure: parts and how they connect | One static diagram |
| A mechanism that changes over time | A diagram with steps, or one picture for each state |
| A fact or a comparison | A sentence or a table |

- Draw only the parts that the text explained before that point.
- Do not draw an arrow to a part that the reader cannot see.
- Do not start a document for newcomers with an interactive model. The reader does not know yet what the
  controls mean.

## Test With a Reader

The author cannot see the gaps, because the author knows the answer. A script finds a broken link. It does not
find a confusing order.

1. Read only the headings and the first sentence of each section. They must tell the story in order.
2. List each word of the subject with the place where the text first uses it. The explanation must come at or
   before that place.
3. Give the text to a person who does not know the subject. Ask them where they stopped, and ask them to tell
   you what happens in the example.
4. When no person is available, give the text to an agent without the conversation, and ask the same two
   questions. This test is weaker. Say in your report that no person read the text.

Correct the order first, and the sentences after that.

## Checklist

- [ ] The document has one kind and one reader
- [ ] The start says what the reader must know
- [ ] The first example is small, complete, and shows its result
- [ ] The text explains each word of the subject before it uses the word
- [ ] Each section starts from something that the reader saw before
- [ ] One example continues through the document
- [ ] Internals, options and comparisons come last
- [ ] No section exists only because a template has it
- [ ] The reader needs no file or folder that the document does not show
- [ ] A person who does not know the subject read the text, or the report says that no person did

## Sources

- [Diátaxis](https://diataxis.fr/): the kinds of documentation, and the move "from the concrete and
  particular, towards the general and abstract" in a tutorial
- [Technical Writing One: Audience](https://developers.google.com/tech-writing/one/audience): the curse of
  knowledge, which makes an expert forget what a newcomer does not know
- [Technical Writing Two: Large documents](https://developers.google.com/tech-writing/two/large-docs): new
  information at the time when the reader needs it
- [Minimalism](https://aura-lab.siue.edu/theories/minimalism/), by John M. Carroll: a real task first, and no
  more text than the task needs
- [The Expertise Reversal Effect](https://doi.org/10.1207/s15326985ep3801_4): help that newcomers need can
  have a negative effect for an expert, so choose one reader
