import asyncio

from shiny import reactive
from shiny.express import ui
from shinychat.express import Chat

ui.page_opts(title="Scroll on Send Test")

chat = Chat(id="chat")

# Fill chat with enough messages to make it scrollable
initial_messages = [
    f"Message {i}: padding to fill the chat area." for i in range(20)
]

chat.ui(height="400px")


@reactive.effect
async def _():
    for message in initial_messages:
        await chat.append_message(message)


@chat.on_user_submit
async def handle_user_input(user_input: str):
    await asyncio.sleep(0.5)
    await chat.append_message(f"You said: {user_input}")
