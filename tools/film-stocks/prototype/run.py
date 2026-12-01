import new, looks, sys
sys.argv=['x',sys.argv[1],sys.argv[2]]
exec(open('looks.py').read().split("if __name__=='__main__':")[1].replace('\n    ','\n'), {**looks.__dict__,'sys':sys})
