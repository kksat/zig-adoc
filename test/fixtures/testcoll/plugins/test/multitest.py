from __future__ import annotations


class TestModule(object):

    def tests(self):
        return {
            'first_test': first_test,
            'second_test': second_test,
        }


def first_test(value):
    return True


def second_test(value):
    return False
