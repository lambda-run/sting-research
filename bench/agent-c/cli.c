/* CLI entry point; the agent core and SDK are in libminagent.a. */
int minagent_cli_main(int argc, char **argv);
int main(int argc, char **argv) {
	return minagent_cli_main(argc, argv);
}
