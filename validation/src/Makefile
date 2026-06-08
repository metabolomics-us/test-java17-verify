# usage (on head): module load gnu13 openmpi5 && make
mpi_hello: mpi_hello.c
	mpicc -O2 -o $@ $<

clean:
	rm -f mpi_hello
