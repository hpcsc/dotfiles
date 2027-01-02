# The Kind of Document Decides the Order of Its Ideas

A newcomer who learns a subject needs a small example first. A person who must make a choice needs the claim
first. One order does not work for both, so choose the kind of document before you write the first sentence.

This guideline governs the order of ideas. `asd-ste100.md` governs the sentences. A text can obey each sentence
rule and still confuse its reader, because the order is wrong.

## Choose the Kind

The question of the reader shows the kind:

| The reader asks | Kind | Order |
| --- | --- | --- |
| What is this, and how does it work? | Tutorial | One small case from start to end, then one new idea at a time |
| When, why, or which one? | Design note | The claim, one problem that shows it, the options, the rule, and when the rule does not apply |
| How do I do this task? | How-to guide | The result, what the reader must have, the steps |
| What is the name, the value or the rule? | Reference | One entry for each item |
| What did you find, or what do you propose? | Report or proposal | The result, then what supports it |

One document has one kind. When a text needs two kinds, write two documents and link them. Some short look-up
sections at the end of a tutorial, such as a table of commands, are not a second kind.

The title and the order show the kind. Do not add a label or a field for it, unless a script or a page uses it.

## Rules for All Kinds

### Choose One Reader

Write down three things before you start: what the reader knows, what they do not know, and what they can do at
the end.

- Say near the start what the reader must know, and what the text does not cover. In a design note and in a
  report, the claim or the result comes before that.
- Do not write for a newcomer and an expert in one text. The help that a newcomer needs can make the text
  worse for an expert. Give the expert a reference.
- Explain each word that the reader does not know before the text uses it.
- Write for a person who has only this document. Do not refer to a file, a folder or a conversation that they
  cannot open.

Examples:

- Bad: `See example/lib/studio/bookings.ex for the full module.`
- Good: show the module in the text, or say what it does in one sentence.
- Bad: `The producer fetches jobs with SKIP LOCKED.` The text did not explain `producer` or `SKIP LOCKED`.
- Good: `Each queue has one process that takes jobs from the table. Oban calls it the producer.`

### Let the Subject Decide the Sections

The kind gives the order. It does not give a list of sections to fill, and the numbered parts in the sections below
are not headings. A fixed number of ideas, or a section that each document must have, makes the writer fill space or
cut the subject.

- Bad: each tutorial has a section with the name "Five Ideas", also when the subject has three ideas or eight.
- Good: a section exists because the reader needs it at that point.

Delete a section when the text reads the same without it.

### Use a Diagram Only When Words Are Not Enough

| What you show | Form |
| --- | --- |
| A structure: parts and how they connect | One static diagram |
| A mechanism that changes over time | A diagram with steps, or one picture for each state |
| A fact or a comparison | A sentence or a table |

- Draw only the parts that the text explained before that point.
- Do not draw an arrow to a part that the reader cannot see.

## Carry the Reader From One Section to the Next

A reader continues when they want to know what happens next. A list of correct facts does not give them a reason
to continue, also when each sentence is short and clear.

### Where the Rules Apply

They apply to story sections. In a design note, each section is a story section. A report has them only when it tells
events in their order. A how-to guide and a reference have none. A tutorial has both kinds of section:

| Section | How to know it | What it needs |
| --- | --- | --- |
| Story section | The case continues, or the problem comes from the section before | The five rules below |
| Look-up section | A reader opens it for one fact: symbols, options, tools, deployment, comparisons | One sentence at its start that says what it contains |

When you are not sure, it is a look-up section. If two sections can change places and nobody sees it, they are
look-up sections, or the link between them is missing.

### The Five Rules

- **Tell one case in the order that it happens.** Say who acts, and why: a member books a class, the server
  stops, the job runs again. Use a real case when you have one. Say that it is an example when you do not.
- **Show the common solution before the better one.** Take the solution that most people choose, and say why it
  looks correct. Then show where it fails. The reader now wants the better one. In a tutorial, this starts after the
  first small case, which must work.
- **Leave one point open at the end of a section, and answer it in the next one.** Take the point from the case, and
  write it as a statement, not as a rhetorical question. When no honest open point exists, write none. A problem that
  the writer invents, or the same form at each end, reads as a template.
- **Give the full rule after the case.** A design note gives its claim in the first paragraph, but the reasons and the
  limits come when the reader saw what goes wrong. A word for the solution, such as `idempotent`, comes after the
  problem too.
- **Link the sentences.** Words such as `so`, `then`, `but` and `because` say how a sentence follows from the one
  before. Without them, short sentences read as a list. Use a list or a table for facts that stand side by side, and
  linked sentences for events and for an argument.

Example, for the end of a section about retries:

- Bad: `Oban runs a failed job again. Oban also has unique jobs. A unique job is a check at the insert.`
- Good: `The job failed, so Oban runs it again. But the first attempt charged the card before it failed. Now the
  member pays two times. The second attempt must know what the first one did.` The next section shows how.

Do not add people, feelings or suspense that the subject does not have. The case itself is the story.

## Tutorial

The reader does not know the subject. Go from the concrete case to the general rule.

Show one small case from start to end first:

- Use the smallest case that does a real task. The reader must know why a person wants the result.
- Show all the code of the case, and what the reader sees after each step.
- Where a reader often types or selects something wrong, say how they can see it and how to correct it.
- Leave out error handling, options and configuration that the case does not need.
- End with a table that says which later section goes deeper into which part. Then name the first point that the small
  case left open.

Then add one new idea at a time:

- Start each story section with one to three sentences that link it to something that the reader saw before.
- Change the same example. A new example makes the reader learn a second situation as well as the new idea.
- Follow the rules in "Carry the Reader From One Section to the Next".
- Show a large module in pieces, each with its reason. Show the whole only when the reader knows each line.

Put internals, options, rare cases, comparisons with other tools and reference tables last. Most of these are look-up
sections. A reader who stops in the middle must have something that works. A comparison helps only a reader who knows
the other tool, so a reader must be able to skip it.

Do not start with an interactive model. The reader does not know yet what the controls mean.

Example, for a tutorial about a job queue:

- Bad: processes, then queues, then plugins, then retries, then the first complete job in section 6.
- Good: a member books a class, and the application sends an email. The reader sees the code that inserts the
  job, the row in the table, the worker that runs, and the row after the job. Queues, retries and plugins
  each get a later section.

## Design Note

The reader knows the subject and must make a choice. A slow start wastes their time.

1. **The claim.** The first paragraph says what to do, or which question decides it.
2. **One problem that shows it.** Use one concrete case, and keep it through the whole note. Show what goes
   wrong.
3. **The options.** Start with the one that most people choose. Say what each real option solves and what it costs.
   Leave out an option that nobody proposes.
4. **The rule.** Say how to choose, as a question that the reader can ask about their own code.
5. **When the rule does not apply.** A rule without limits teaches the reader to use it in the wrong place.

Do not explain the basics of the subject. Say what the reader must know, and link to a tutorial.

Example, for a note about a job that reads, decides and writes:

- Bad: what a race is, the history of locks, six kinds of locks, and a conclusion that says "it depends".
- Good: "The write must check again the fact that the decision used." Then the note shows a job that closes a
  support ticket just after the customer replied. It compares two corrections and their costs. It ends with the
  question that picks one, and with the case where the other one is correct.

## How-to Guide

The reader knows the subject and wants to complete one task now.

1. **The result.** Say in one sentence what the reader has at the end.
2. **What the reader must have** before step 1: tools, access and versions.
3. **The steps**, in the order of the work. Give one action in each step, and say how to see that it worked.
4. **What can go wrong**, next to the step where it happens.

Leave out the reasons, except where a reader without the reason does the wrong thing. Link to the tutorial or the
design note.

Example, for a guide about a new column in a table:

- Bad: `Step 4: run the migration correctly.`
- Good: step 4 gives the command `mix ecto.migrate`, and says that the last line of the output starts with
  `== Migrated`.

## Reference

The reader knows what to look for, and reads one entry.

- Give all entries the same form, with the same parts in the same order.
- Sort the entries as the reader searches: by name, or in the groups of the subject.
- Make each entry complete alone. The reader did not read the entry before it.
- Do not teach and do not argue. Link to the tutorial or the design note.

Example, for a list of rules:

- Bad: some rules have an example, some have a story, and some have only a name.
- Good: each rule has its text, one example, the reason, and the case where a reader can break it.

## Report or Proposal

The reader has little time, and must act on the text.

1. **The result or the proposal**, in one or two sentences.
2. **What the reader must decide**, if there is something.
3. **What supports it.** Sort the facts by their weight, not by the order of your work. There is one exception: when
   each step looked correct at its time, the order of the events is the argument. Then tell them in that order.
4. **What you did not check**, and what you do not know.

Example, for a report about a slow page:

- Bad: first the logs that you read, then the code that you read, then the cause.
- Good: the cause, the line of code, the proof, and what the correction does not solve.

## Test With a Reader

The author cannot see the gaps, because the author knows the answer. A script finds a broken link. It does not
find a confusing order.

1. Read only the headings and the first sentence of each section. In a tutorial or a design note, they must tell
   the story in order. Then read the last sentences of each story section. They must give a reason to read the next
   section.
2. List each word that the reader does not know, with the place where the text first uses it. The explanation
   must come at or before that place.
3. Give the text to a person who fits the reader that you chose. Ask them where they stopped. Then ask one more
   thing:

   | Kind | Ask the person to |
   | --- | --- |
   | Tutorial | tell you what happens in the example |
   | Design note | make the choice for a case of their own, and say why |
   | How-to guide | do the task, and watch where they stop |
   | Reference | find one fact |
   | Report or proposal | say what they must decide |

4. When no person is available, give the text to an agent without the conversation, and ask the same. This test
   is weaker. Say in your report that no person read the text.

Correct the order first, and the sentences after that.

## Checklist

For all kinds:

- [ ] The document has one kind and one reader
- [ ] The text says near its start what the reader must know, and what the text does not cover
- [ ] The text explains each word that the reader does not know before it uses the word
- [ ] The reader needs no file or folder that the document does not show
- [ ] No section exists only because a template has it
- [ ] A person read the text, or the report says that no person did

For a tutorial:

- [ ] The first example is small, complete, and shows its result
- [ ] Each story section starts from something that the reader saw before
- [ ] Each story section leaves a point open for the next one, where an honest one exists
- [ ] One example continues through the story sections
- [ ] Each look-up section says at its start what it contains
- [ ] Where a reader often types or selects something wrong, the text says how to see it and how to correct it
- [ ] Internals, options and comparisons come last

For a design note:

- [ ] The first paragraph gives the claim
- [ ] One case continues through the note, and the common solution comes before the better one
- [ ] Each section leaves a point open for the next one, where an honest one exists
- [ ] The text says when the rule does not apply

For the other kinds:

- [ ] How-to guide: each step has one action, and says how to see that it worked
- [ ] Reference: all entries have the same form
- [ ] Report or proposal: the result comes first, and the text says what nobody checked

Sources: [Diátaxis](https://diataxis.fr/), Google Technical Writing on
[audience](https://developers.google.com/tech-writing/one/audience) and on
[large documents](https://developers.google.com/tech-writing/two/large-docs),
[minimalism](https://aura-lab.siue.edu/theories/minimalism/) by John M. Carroll, and
[the expertise reversal effect](https://doi.org/10.1207/s15326985ep3801_4).
