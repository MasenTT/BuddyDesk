#!/usr/bin/env python3
import sys

# Do not create an unsigned __pycache__ inside the installed application.
sys.dont_write_bytecode=True
from task_event_publisher import main

if __name__=="__main__":
    raise SystemExit(main('ChatGPT Work'))
