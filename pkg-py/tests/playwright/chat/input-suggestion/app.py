import shiny.express  # noqa: F401
from shiny import reactive
from shinychat.express import Chat

suggestions1 = """
<p>Here is the <span data-testid="first" class='suggestion'>1st input suggestion</span>.
And here is a <span data-testid="second" class='suggestion' data-suggestion='The actual suggestion'>2nd suggestion</span>.
Finally, a <img data-testid="third" data-suggestion='A 3rd, image-based, suggestion' src='shiny-hex.svg' height="50px" alt='Shiny logo'> image suggestion.</p>
"""

suggestion2 = """
<p>On the other hand, <span data-testid="fourth" class="suggestion submit">this suggestion will auto-submit</span>.
And <span data-testid="fifth" data-suggestion="another suggestion" data-suggestion-submit="true">this suggestion will also auto-submit</span>.</p>
"""

chat = Chat("chat")

chat.ui()


@reactive.effect
async def _():
    await chat.append_message(suggestions1)
    await chat.append_message(suggestion2)


@chat.on_user_submit
async def on_user_submit(message: str):
    await chat.append_message(f"You said: {message}")
