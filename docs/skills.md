# Skills

Skills are behavioral instruction blocks. They tell the model *how* to behave — tone, structure, citation style, output format — rather than providing data or executing actions. They are distinct from tools (which do things) and memory (which supplies context).

Think of a skill like a standing order to an employee: "Always send replies in plain English, no bullet points." The order sits at the top of every conversation without the employee needing to be reminded each time.

| Library handles | You implement |
|---|---|
| Injection as separate system blocks | Skill class with `skill_name` and `content` |
| Per-block prompt caching (Anthropic) | `def self.content(**kwargs)` for context-sensitive behavior |
| Skill context (`{ message:, context: }`) passed at call time | — |

---

## Defining a skill

Inherit from `ApplicationSkill` (which inherits from `ActiveAI::Skill::Base`):

```ruby
class ActiveVoiceSkill < ApplicationSkill
  skill_name "active_voice"
  content "Write in active voice. Avoid passive constructions."
end
```

**Required DSL declarations:**

| DSL | Description |
|---|---|
| `skill_name "..."` | Unique identifier for this skill |
| `content "..."` | Inline instruction text (static skills) |
| `prompt_file :name` | Loads content from `app/ai/skills/prompts/name.md.erb` at class load time |

---

## File-based skill content

For longer instructions that benefit from being maintained as a separate file, use `prompt_file` instead of inline `content`:

```ruby
class EditingGuidelinesSkill < ApplicationSkill
  skill_name "editing_guidelines"
  prompt_file :editing_guidelines
  # → app/ai/skills/prompts/editing_guidelines.md.erb
end
```

The file is rendered once at class load time (on every reload in development, once in production). It renders without instance context — no `@ivars` or instance methods are available in the ERB template, only static content.

Use `prompt_file` when:
- The instruction runs longer than a few sentences
- You want syntax highlighting and line-by-line editing in a `.md.erb` file
- The content is too long to maintain cleanly inline in Ruby

Use inline `content` for short, simple directives. Use dynamic `def self.content(**kwargs)` when the instructions must vary at runtime.

---

## Dynamic skills

`content` can accept keyword arguments for context-sensitive instructions:

```ruby
class ToneSkill < ApplicationSkill
  skill_name "tone"

  def self.content(message: nil, context: nil, **)
    if context.to_s.include?("formal")
      "Use a formal, professional tone throughout."
    else
      "Use a conversational, approachable tone."
    end
  end
end
```

When the agent calls `to_definition(skill_context)`, ActiveAI checks whether `content` accepts kwargs. If it does, it calls `content(**context)`. If it doesn't (passive skill), it calls `content` with no arguments.

The skill context is `{ message: @message, context: @context }` — the agent's current message and document context.

---

## Registering skills on an agent

`skills` takes one or more arguments. Classes, arrays of classes and inline strings can be mixed, and all forms can be combined across calls on the same agent:

```ruby
class WritingAgent < ApplicationAgent
  skills ToneSkill                                # one class
  skills BlogStructureSkill, CitationStyleSkill   # several
  skills [VoiceSkill, HeadlineSkill]              # an array
  skills "Never use the word 'utilize'."          # inline string, an anonymous skill
end
```

Skills accumulate: each `skills` call appends to the list, and a subclass inherits its parent's skills and can add more.

### Conditional skills

`if:` and `unless:` decide on each call whether a class-level skill is loaded. Each takes a lambda, which runs on the agent instance (so `@message`, `@context` and the agent's own methods are available), or the name of an agent method. A trailing block works as `if:`.

```ruby
class WritingAgent < ApplicationAgent
  skills FormalToneSkill, if: -> { @context.to_s.include?("formal") }
  skills LegalDisclaimerSkill, unless: :internal?
  skills(CitationSkill) { @context.present? }

  private

  def internal? = @context.to_s.include?("internal")
end
```

- `if:` and `unless:` together: the skill loads only when both allow it.
- A condition covers every skill named in that one `skills` call.
- Conditions are inherited along with the skills.
- Don't declare the same skill class twice with different conditions: the later condition replaces the earlier one for both entries.
- A condition that is not a lambda, block or method name raises `ArgumentError` when the class loads.

---

## Per-call skills

Pass skill instances directly when creating an agent for runtime-configured instructions:

```ruby
custom_skill = OpenStruct.new(id: "tone", name: "tone", content: current_user.preferred_tone)

WritingAgent.new(
  message: "Write a summary.",
  skills:  [custom_skill]
)
```

Per-call skills are merged with class-level skills. The model receives all of them.

---

## How skills reach the model

Each skill becomes a separate system block in the provider request. On Anthropic, each block gets its own cache control marker — so a skill that rarely changes (structure guidelines) can be cached independently from one that changes per-request (tone from user preferences).

This is why skills are separate from the system prompt: they allow granular caching that a single merged system string cannot.

---

## Skills vs memory

| | Skills | Memory |
|---|---|---|
| Purpose | Behavioral instructions | Historical context |
| Changes? | Rarely (deploy-time) | Every session |
| Declared? | Class-level DSL | `recall_memory` DSL |
| Cached? | Yes, per-block | No |
| Signal weight | Instruction | Soft signal |

Memory is prepended to the system prompt as a "soft signal, not instruction" block. Skills are active behavioral directives. Keep them separate.
