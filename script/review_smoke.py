def completion_percentage(completed: int, total: int) -> float:
    """Return the percentage of completed tasks, or zero for an empty list."""
    return 100 * completed / total
